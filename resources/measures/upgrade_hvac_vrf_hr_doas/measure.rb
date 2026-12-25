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
class HvacVrfHrDoas < OpenStudio::Measure::ModelMeasure
  # human readable name
  def name
    'hvac_vrf_hr_doas'
  end

  # human readable description
  def description
    'This model replaces the existing HVAC system with a VRF(HR) + DOAS system.'
  end

  # human readable description of modeling approach
  def modeler_description
    'This model replaces the existing HVAC system with a VRF(HR) + DOAS system.'
  end

  # define the arguments that the user will input
  def arguments(_model)
    args = OpenStudio::Measure::OSArgumentVector.new

    # define defrosting strategy
    vrf_defrost_strategies = OpenStudio::StringVector.new
    vrf_defrost_strategies << 'reverse-cycle'
    vrf_defrost_strategies << 'resistive'
    vrf_defrost_strategy = OpenStudio::Measure::OSArgument.makeChoiceArgument('vrf_defrost_strategy',
                                                                              vrf_defrost_strategies, true)
    vrf_defrost_strategy.setDisplayName('Defrost strategy')
    vrf_defrost_strategy.setDefaultValue(vrf_defrost_strategies[0])
    args << vrf_defrost_strategy

    # disable defrosting mode?
    disable_defrost = OpenStudio::Measure::OSArgument.makeBoolArgument('disable_defrost', true)
    disable_defrost.setDisplayName('Disable defrost?')
    disable_defrost.setDescription('')
    disable_defrost.setDefaultValue(false)
    args << disable_defrost

    # upsizing allowance
    upsizing_allowance_pct = OpenStudio::Measure::OSArgument.makeDoubleArgument('upsizing_allowance_pct', true)
    upsizing_allowance_pct.setDisplayName('Upsizing allowance (in %) from cooling design load for heating dominant buildings')
    upsizing_allowance_pct.setDescription('25% upsizing allowance is the same as 125% from the original size. Setting this value to zero means not applying upsizing.')
    upsizing_allowance_pct.setDefaultValue(0.0)
    args << upsizing_allowance_pct

    # apply/not-apply measure
    apply_measure = OpenStudio::Measure::OSArgument.makeBoolArgument('apply_measure', true)
    apply_measure.setDisplayName('Apply measure?')
    apply_measure.setDescription('')
    apply_measure.setDefaultValue(true)
    args << apply_measure

    args
  end

  # --------------------------------------- #
  # HVAC creator specs
  # --------------------------------------- #

  # cooling EIR modifier curve (function of part-load ratio) of the outdoor units, in place of the one of the Daikin component
  # curve derived from comparing PLR performance between Daikin data, Mitsubishi data, and Daikin spec sheet
  COOLING_EIR_FPLR = { name: 'VRF HR Cooling EIR fPLR', type: 'Cubic', coefficients: [0.431522, -2.159775, 6.030002, -3.301749],
                       min_x: 0.25, max_x: 1.0, min_out: 0.272542771, max_out: 1.0 }.freeze

  # curves the outdoor units have from the Daikin component: the key of the spec, the curve of the component, and the name
  DAIKIN_COMPONENT_CURVES = {
    cooling_cap_fcr: ['coolingCombinationRatioCorrectionFactorCurve', 'VRF HR Cooling Capacity fCR'],
    cooling_plf_fplr: ['coolingPartLoadFractionCorrelationCurve', 'VRF HR Cooling PLF fPLR'],
    heating_eir_fplr: ['heatingEnergyInputRatioModifierFunctionofLowPartLoadRatioCurve', 'VRF HR Heating EIR fPLR'],
    heating_cap_fcr: ['heatingCombinationRatioCorrectionFactorCurve', 'VRF HR Heating Capacity fCR'],
    heating_plf_fplr: ['heatingPartLoadFractionCorrelationCurve', 'VRF HR Heating PLF fPLR'],
    defrost_eir_ft: ['defrostEnergyInputRatioModifierFunctionofTemperatureCurve', 'VRF HR Defrost EIR fT']
  }.freeze

  # curves of temperature the outdoor units have from the performance json. A single curve covers all outdoor temperatures
  DAIKIN_TEMPERATURE_CURVES = {
    cooling_cap_ft: 'CCAPFT_Daikin_RELQ_100CR_120MBH',
    cooling_eir_ft: 'CEIRFT_Daikin_RELQ_100CR_120MBH',
    heating_cap_ft: 'HCAPFT_Daikin_RELQ_100CR_120MBH',
    heating_eir_ft: 'HEIRFT_Daikin_RELQ_100CR_120MBH'
  }.freeze

  # the performance of an outdoor unit, from the data files of the measure
  # @param names [Set<String>] names that are taken
  # @return [Array] the curves section of an HVAC creator spec and a Hash of keys of a vrf_info entry, or nil after registering an error
  def outdoor_unit_performance(runner, std, names)
    # load data in osc format
    file_name = 'DAIKIN-REYQ 72 '
    path_data = OpenStudio::Path.new("#{File.dirname(__FILE__)}/resources/vrf performance curves/outdoor unit/Daikin-REYQ72T/files/#{file_name}.osc")
    unless OpenStudio.exists(path_data)
      runner.registerError("Unable to find the file #{file_name}.osc")
      return nil
    end
    component = OpenStudio::OSVersion::VersionTranslator.new.loadComponent(path_data)
    unit = component.is_initialized ? component.get.getAirConditionerVariableRefrigerantFlows.first : nil
    if unit.nil?
      runner.registerError("Cannot load new_object component '#{file_name}.osc'")
      return nil
    end

    curves = [COOLING_EIR_FPLR.merge(name: unused_name(COOLING_EIR_FPLR[:name], names))]
    # TODO: the measure used to read the number of compressors of the component too, which is 1, but never applied it. The units have 3
    # TODO: the part-load fraction curves have 1 as the lowest and the highest x, so they always give 1 and cycling costs nothing
    keys = {
      min_oa_temp_cooling_c: unit.minimumOutdoorTemperatureinCoolingMode,
      max_oa_temp_cooling_c: unit.maximumOutdoorTemperatureinCoolingMode,
      max_oa_temp_heating_c: unit.maximumOutdoorTemperatureinHeatingMode,
      min_oa_temp_hr_c: unit.minimumOutdoorTemperatureinHeatRecoveryMode,
      max_oa_temp_hr_c: unit.maximumOutdoorTemperatureinHeatRecoveryMode,
      min_plr: unit.minimumHeatPumpPartLoadRatio,
      heating_curve_oa_temp_type: unit.heatingPerformanceCurveOutdoorTemperatureType,
      heat_recovery_transition: {
        cooling_cap_fraction: unit.initialHeatRecoveryCoolingCapacityFraction,
        cooling_cap_time_constant_hr: unit.heatRecoveryCoolingCapacityTimeConstant,
        cooling_energy_fraction: unit.initialHeatRecoveryCoolingEnergyFraction,
        cooling_energy_time_constant_hr: unit.heatRecoveryCoolingEnergyTimeConstant,
        heating_cap_fraction: unit.initialHeatRecoveryHeatingCapacityFraction,
        heating_cap_time_constant_hr: unit.heatRecoveryHeatingCapacityTimeConstant,
        heating_energy_fraction: unit.initialHeatRecoveryHeatingEnergyFraction,
        heating_energy_time_constant_hr: unit.heatRecoveryHeatingEnergyTimeConstant
      },
      cooling_eir_fplr: curves.first[:name]
    }
    DAIKIN_COMPONENT_CURVES.each do |key, (curve, name)|
      keys[key] = unused_name(name, names)
      curves << curve_spec(unit.public_send(curve).get, keys[key])
    end

    # load tables
    standards_data_curve = JSON.parse(File.read("#{File.dirname(__FILE__)}/resources/performance_maps_Daikin_RELQ_100CR_120MBH.json"))
    DAIKIN_TEMPERATURE_CURVES.each do |key, name|
      keys[key] = unused_name(name, names)
      curves << table_spec(std.model_find_object(standards_data_curve['tables']['curves'], 'name' => name)).merge(name: keys[key])
    end
    [curves, keys]
  end

  # the spec of a cubic or biquadratic curve object, with the limits it has
  def curve_spec(curve, name)
    if curve.to_CurveCubic.is_initialized
      curve = curve.to_CurveCubic.get
      spec = { type: 'Cubic', coefficients: [curve.coefficient1Constant, curve.coefficient2x, curve.coefficient3xPOW2, curve.coefficient4xPOW3] }
    else
      curve = curve.to_CurveBiquadratic.get
      spec = { type: 'Biquadratic',
               coefficients: [curve.coefficient1Constant, curve.coefficient2x, curve.coefficient3xPOW2, curve.coefficient4y, curve.coefficient5yPOW2, curve.coefficient6xTIMESY],
               min_y: curve.minimumValueofy, max_y: curve.maximumValueofy }
    end
    spec.merge!(name: name, min_x: curve.minimumValueofx, max_x: curve.maximumValueofx)
    spec[:min_out] = curve.minimumCurveOutput.get if curve.minimumCurveOutput.is_initialized
    spec[:max_out] = curve.maximumCurveOutput.get if curve.maximumCurveOutput.is_initialized
    spec
  end

  # the spec of a lookup table of the performance json; each data point is a string of its independent variables and then its output
  def table_spec(data)
    num_ind_var = data['number_independent_variables'].to_i
    # data points are sorted in ascending order of the independent variables
    points = data.select { |key, _value| key.include?('data_point') }.values.map { |value| value.split(',').map(&:to_f) }.sort
    variables = (0...num_ind_var).map do |i|
      { values: points.map { |point| point[i] }.uniq,
        min: data["minimum_independent_variable_#{i + 1}"].to_f,
        max: data["maximum_independent_variable_#{i + 1}"].to_f,
        unit_type: data["input_unit_type_x#{i + 1}"].to_s }
    end
    { name: data['name'], type: 'TableLookup', independent_variables: variables, output_values: points.map { |point| point[num_ind_var] },
      output_unit_type: data['output_unit_type'] }
  end

  # a name for a new object that no other has, numbered like OpenStudio does
  # @param taken [Set<String>] the names there are, in lower case. The new name is added
  def unused_name(name, taken)
    number = 0
    unused = name
    unused = "#{name} #{number += 1}" while taken.include?(unused.downcase)
    taken << unused.downcase
    unused
  end

  # names of the objects of the model that stay when the systems to be replaced are gone
  # @param air_loops [Array<OpenStudio::Model::AirLoopHVAC>] air loops that go
  # @param thermal_zones [Array<OpenStudio::Model::ThermalZone>] zones whose equipment goes, but for exhaust fans
  # @return [Set<String>] the names, in lower case
  def names_that_stay(model, air_loops, thermal_zones)
    going = air_loops.flat_map do |air_loop|
      outdoor_air = air_loop.airLoopHVACOutdoorAirSystem
      components = air_loop.components.reject { |component| component.to_ThermalZone.is_initialized }
      [air_loop, *components, *(outdoor_air.is_initialized ? outdoor_air.get.components : [])]
    end
    going += thermal_zones.flat_map { |zone| zone.equipment.reject { |equipment| equipment.to_FanZoneExhaust.is_initialized } }
    going_handles = Set.new
    until going.empty?
      object = going.pop
      next unless going_handles.add?(object.handle.to_s)

      # what is inside, such as the coils of a unitary system
      parent = object.to_ParentObject
      going.concat(parent.get.children) if parent.is_initialized
    end
    model.modelObjects.reject { |object| going_handles.include?(object.handle.to_s) }.to_set { |object| object.name.to_s.downcase }
  end

  # HVAC creator spec that takes away the systems of the zones to be upgraded
  # @param air_loops [Array<OpenStudio::Model::AirLoopHVAC>] air loops to remove
  # @param thermal_zones [Array<OpenStudio::Model::ThermalZone>] zones to remove the equipment of, but for exhaust fans
  # @param plant_loops [Array<OpenStudio::Model::PlantLoop>] plant loops to remove if nothing uses them any more
  # @return [Hash] the spec
  def removal_spec(air_loops, thermal_zones, plant_loops)
    operations = [
      { operation: 'remove', select: { what: 'air_loop', name: air_loops.map { |air_loop| air_loop.name.to_s } } },
      { operation: 'remove', optional: true,
        select: { what: 'component', role: ['zone_equipment', 'air_terminal'], of: { what: 'zone', name: thermal_zones.map { |zone| zone.name.to_s } } } }
    ]
    unless plant_loops.empty?
      operations << { operation: 'remove', only_unused: true, select: { what: 'plant_loop', name: plant_loops.map { |plant_loop| plant_loop.name.to_s } } }
    end
    { retrofit_info: operations }
  end

  # HVAC creator spec of the VRF system: an outdoor unit with heat recovery for each floor and an indoor unit in each zone
  # @param thermal_zones_per_floor [Hash] thermal zones by the z-coordinate of their floor
  # @param doas_zones [Array<OpenStudio::Model::ThermalZone>] zones the DOAS serves
  # @param performance [Array] what outdoor_unit_performance returns
  # @param names [Set<String>] names that are taken
  # @return [Hash] the spec
  def vrf_spec(model, thermal_zones_per_floor, doas_zones, performance, names)
    curves, performance_keys = performance
    spec = { curves: curves, vrf_info: [], zone_info: [] }
    thermal_zones_per_floor.each_value do |thermal_zones|
      # the second floor of a zone over two floors, which is an error
      next if thermal_zones.empty?

      unit_name = unused_name("#{thermal_zones.size} Zone VRF System", names)
      max_equiv_distance, max_net_vert_distance = get_max_vrf_pipe_lengths(model, thermal_zones)
      # TODO: the two arguments about defrost have no effect: the units keep the defrost of the library's default unit, which is with
      # the reverse cycle and on demand
      # the vertical height is negative for a unit above its zones, as the EnergyPlus Input Output Reference has it
      spec[:vrf_info] << {
        name: unit_name,
        master_zone_name: thermal_zones[0].name.to_s,
        priority_control_type: 'LoadPriority',
        heat_recovery: true,
        min_oa_temp_heating_c: -30.0,
        equivalent_pipe_length_m: max_equiv_distance,
        vertical_pipe_height_m: max_net_vert_distance,
        **performance_keys
      }
      thermal_zones.each { |zone| spec[:zone_info] << vrf_zone_spec(zone.name.to_s, unit_name, doas_zones.include?(zone), names) }
    end
    spec
  end

  # HVAC creator spec of the indoor unit of a zone
  # @param on_doas [Boolean] whether the DOAS serves the zone
  # @param names [Set<String>] names that are taken
  # @return [Hash] a zone_info entry
  def vrf_zone_spec(zone_name, unit_name, on_doas, names)
    terminal = {
      obj_type: 'ZoneHVACTerminalUnitVariableRefrigerantFlow',
      name: unused_name("#{zone_name} VRF Terminal Unit", names),
      cu_name: unit_name,
      availability_sch_name: 'AlwaysOn',
      op_mode_sch_name: 'AlwaysOff',
      no_ventilation: true,
      fan: { name: unused_name("#{zone_name} VRF Unit Cycling Fan", names), pressure_rise_pa: 300.0, motor_eff: 0.8, fan_total_eff: 0.6 }
    }
    # TODO: the indoor units of zones without outdoor air, which the DOAS does not serve, get no electric backup coil
    if on_doas
      terminal[:supplemental_heating_coil] = { obj_type: 'CoilHeatingElectric', name: unused_name("#{terminal[:name]} Supplemental Electric Htg Coil", names) }
      # the VRF terminal has cooling and heating sequence 1, ahead of the DOAS terminal. Putting the DOAS terminal
      # first (EnergyPlus I/O guidance) cut unmet heating in the 2026 R1 10k_4 test but raised unmet cooling by
      # about 230 h in most VRF buildings, so the original order stays
      terminal[:equipment_list_position] = { cool_priority: 1, heat_priority: 1 }
    end
    # supply air at 55F for cooling and 104F for heating
    { zone_name: zone_name, zone_equipment: [terminal], zone_sizing: { clg_dsgn_sup_air_temp_f: 55.0, htg_dsgn_sup_air_temp_f: 104.0 } }
  end

  # HVAC creator spec of the DOAS, with energy recovery, two-speed DX cooling and electric resistance heating
  # Real energy recovery units stop the wheel and open bypass dampers when recovery would not help (90.1 section 6.5.6.1),
  # which removes the wheel's added fan pressure; EnergyPlus charges Nominal Electric Power whenever the HX is available.
  # An EMS program keeps the HX available only when it would warm or cool the outdoor air toward its outlet setpoint.
  # @param name [String] name of the air loop
  # @param thermal_zones [Array<OpenStudio::Model::ThermalZone>] zones to serve, which all need outdoor air
  # @param availability_schedule [OpenStudio::Model::Schedule] when the DOAS runs
  # @param climate_zone_classification [String] ASHRAE climate zone, such as '5A'
  # @param names [Set<String>] names that are taken
  # @return [Hash] the spec
  def doas_spec(model, name, thermal_zones, availability_schedule, climate_zone_classification, names)
    # DOAS temperature supply settings - colder cooling discharge air for humid climates
    doas_dat_clg_c, doas_dat_htg_c, doas_type =
      if ['1A', '2A', '3A', '4A', '5A', '6A', '7', '7A', '8', '8A'].include?(climate_zone_classification)
        [12.7778, 19.4444, 'ERV']
      else
        [15.5556, 19.4444, 'HRV']
      end

    # get design outdoor air flow rate
    # this is used to estimate wheel "fan" power
    # design OA via the standards helper: it honours the Maximum method (Title 24 zones) and divides air changes
    # per hour by 3600; the old hand sum always added per-area and per-person and divided air changes by 60
    oa_flow_m3_per_s = thermal_zones.sum { |z| OpenstudioStandards::ThermalZone.thermal_zone_get_outdoor_airflow_rate(z) * z.multiplier }
    # TODO: energy recovery without latent recovery is called ERV too
    hx_name = unused_name("#{name} ERV", names)
    bypass_schedule_name = unused_name("#{hx_name} Bypass Control", names)
    program_number = model.getEnergyManagementSystemPrograms.size + 1
    program_number += 1 while names.any? { |other| other.start_with?("erv_bypass_#{program_number}_") }
    tag = "erv_bypass_#{program_number}"
    fan = { obj_type: 'FanConstantVolume', preset: 'Constant_DOAS_Fan', enduse_subcat: 'DOAS Fans', schedule_name: 'AlwaysOn' }

    {
      schedules: [{ name: bypass_schedule_name, value: 1.0, constant_object: true }],
      air_system_info: [{
        name: name,
        design_info: {
          des_cool_sat_c: doas_dat_clg_c, des_heat_sat_c: doas_dat_htg_c, load_type: 'VentilationRequirement', sizing_option: 'Coincident',
          all_oa_in_cooling: true, all_oa_in_heating: true, des_heat_flow_ratio: 1.0,
          des_return_airflow_frac: 0.9 # 90% return air fraction to account for losses
        },
        availability: { schedule_name: availability_schedule.name.to_s, night_cycle: { control_type: 'CycleOnAnyZoneFansOnly' } },
        oa_control: {
          controller_name: unused_name("#{name} Outdoor Air Controller", names),
          ventilation: { min_limit_type: 'FixedMinimum', min_oa_frac_sch_name: 'AlwaysOn', controller_mv_name: unused_name("#{name} Mechanical Ventilation Controller", names), sys_oa_method: 'ZoneSum' },
          economizer: { type: 'NoEconomizer', reset_min_db: true, reset_max_db: true, reset_max_enthalpy: true, reset_max_oa_frac_sch: true,
                        heat_recovery_bypass_ctrl_type: 'BypassWhenWithinEconomizerLimits' }
        },
        # setpoint manager OA pretreat, on the outlet of the wheel, to control it
        oa_components: [heat_exchanger_spec(hx_name, doas_type, oa_flow_m3_per_s, names).merge(schedule_name: bypass_schedule_name),
                        { spm_type: 'OAPretreat', min_setpt_c: -99.0, max_setpt_c: 99.0, min_setpt_hr_kgpkg: 0.00001, max_setpt_hr_kgpkg: 1.0 }],
        # 1.5 in. of water for the exhaust, which is 1 in. less than for the supply
        supply_inlet_components: [fan.merge(name: unused_name('DOAS Exhaust Fan', names), pressure_rise_inh2o: 1.5)],
        supply_components: [
          { obj_type: 'CoilCoolingDXTwoSpeed', name: unused_name("#{name} 2spd DX Clg Coil", names), preset: 'OS default' },
          { obj_type: 'CoilHeatingElectric', name: unused_name("#{name} Backup Htg Coil", names) },
          fan.merge(name: unused_name('DOAS Supply Fan', names))
        ],
        controls: [{ spm_type: 'OutdoorAirReset', name: unused_name("#{name} Outdoor Air Reset Manager", names),
                     oat_low_c: 15.5556, setpoint_at_oat_low_c: doas_dat_htg_c, oat_high_c: 21.1111, setpoint_at_oat_high_c: doas_dat_clg_c }]
      }],
      zone_info: thermal_zones.map do |zone|
        {
          zone_name: zone.name.to_s,
          air_loop_name: name,
          air_terminal_info: {
            air_terminal_type: 'AirTerminalSingleDuctConstantVolumeNoReheat',
            name: unused_name("#{zone.name} Air Terminal", names),
            equipment_list_position: { cool_priority: 2, heat_priority: 2, sequential_cool_fraction: 0.0, sequential_heat_fraction: 0.0 }
          },
          zone_sizing: { account_for_doas: true, doas_control_strategy: 'NeutralSupplyAir', doas_low_setpoint_c: doas_dat_clg_c,
                         doas_high_setpoint_c: doas_dat_htg_c, htg_max_airflow_fraction: 1.0 }
        }
      end,
      ems_info: [bypass_control_spec(tag, name, hx_name, bypass_schedule_name)]
    }
  end

  # effectiveness at 100% air flow that the standards give an energy recovery wheel
  STANDARDS_WHEEL_EFFECTIVENESS = { sens_eff_heat: 0.7, lat_eff_heat: 0.6, sens_eff_cool: 0.75, lat_eff_cool: 0.6 }.freeze

  # HVAC creator spec of an energy recovery wheel
  # @param doas_type [String] 'ERV' for sensible and latent recovery, 'HRV' for sensible recovery alone
  # @param oa_flow_m3_per_s [Double] design outdoor air flow rate
  # @param names [Set<String>] names that are taken
  # @return [Hash] the spec
  def heat_exchanger_spec(name, doas_type, oa_flow_m3_per_s, names)
    # effectiveness at 100% and 75% of the nominal air flow; assumed 90% airflow returned to unit
    effectiveness =
      case doas_type
      when 'ERV'
        { sens_eff_heat_100: 0.75, sens_eff_heat_75: 0.78, lat_eff_heat_100: 0.61, lat_eff_heat_75: 0.68,
          sens_eff_cool_100: 0.75, sens_eff_cool_75: 0.78, lat_eff_cool_100: 0.55, lat_eff_cool_75: 0.60 }
      when 'HRV'
        { sens_eff_heat_100: 0.84, sens_eff_heat_75: 0.86, lat_eff_heat_100: 0.0, lat_eff_heat_75: 0.0,
          sens_eff_cool_100: 0.83, sens_eff_cool_75: 0.84, lat_eff_cool_100: 0.0, lat_eff_cool_75: 0.0 }
      end
    # the effectiveness at other air flows is a table of what it is over that at 100% air flow
    # TODO: the wheel should have the values above at 75% air flow. They are divided by the effectiveness of the standards at 100% air
    # flow instead of that above, as this measure has always had it, so the HRV recovers more than all sensible heat there in heating
    STANDARDS_WHEEL_EFFECTIVENESS.each do |type, default|
      kind = { sens_eff_heat: 'SensHeat', lat_eff_heat: 'LatHeat', sens_eff_cool: 'SensCool', lat_eff_cool: 'LatCool' }[type]
      effectiveness[:"#{type}_ff"] = {
        type: 'TableLookup',
        name: unused_name("#{name}_#{kind}Eff", names),
        independent_variables: [{ values: [0.75, 1.0], min: 0.0, max: 10.0, unit_type: 'Dimensionless', interpolation: 'Linear', extrapolation: 'Linear' }],
        output_values: [effectiveness.delete(:"#{type}_75"), default],
        normalization_divisor: default,
        min_out: 0.0, max_out: 10.0,
        output_unit_type: 'Dimensionless'
      }
    end

    # the wheel power models the static pressure that the wheel adds, so that bypassing the wheel takes it away
    # fan efficiency ranges from 40-60% (Energy Modeling Guide for Very High Efficiency DOAS Final Report)
    default_fan_efficiency = 0.55
    power = (oa_flow_m3_per_s * 174.188 / default_fan_efficiency) + (oa_flow_m3_per_s * 0.9 * 124.42 / default_fan_efficiency)
    {
      obj_type: 'HeatExchangerAirToAirSensibleAndLatent',
      name: name,
      hx_type: 'Rotary', # rotary is used for fan power modulation when bypass is active. Only affects supply temp control with bypass.
      sa_temp_ctrl: true,
      economizer_lockout: true,
      frost_control_type: 'MinimumExhaustTemperature',
      threshold_temp_c: 1.66667, # 35F, from E+ recommendation
      initial_defrost_time_fraction: 0.167,
      defrost_time_increase_rate: 1.44,
      nom_elec_power_w: power,
      **effectiveness
    }
  end

  # HVAC creator spec of the EMS program that stops the wheel of an air loop
  # @param deadband_c [Double] temperature margin before the wheel runs, deg C
  def bypass_control_spec(tag, air_loop_name, hx_name, schedule_name, deadband_c = 0.5)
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
      # one that is there already, from a DOAS this measure made before, takes the program as well
      calling_managers: [{ name: 'ERV Bypass Control', calling_point: 'AfterPredictorAfterHVACManagers', program_names: ["#{tag}_program"] }]
    }
  end

  # HVAC creator spec of a single zone rooftop unit for each of the zones that keep a system of their own: what the library adds
  # as a PSZ-AC system
  # @return [Hash] the spec
  def single_zone_unit_spec(model, thermal_zones, htg_type)
    OpenstudioStandards::HVAC.capture_hvac_spec(model, zone_groups: false) do |copy|
      zones = thermal_zones.map { |zone| copy.getThermalZone(zone.handle).get }
      OpenstudioStandards::HVAC.model_add_hvac_system(copy, 'PSZ-AC', nil, htg_type, 'Electricity', zones)
    end
  end

  # --------------------------------------- #
  # supporting method
  # --------------------------------------- #
  def get_tabular_data(_model, sql, report_name, report_for_string, table_name, row_name, column_name)
    result = OpenStudio::OptionalDouble.new
    var_val_query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName = '#{report_name}' AND ReportForString = '#{report_for_string}' AND TableName = '#{table_name}' AND RowName = '#{row_name}' AND ColumnName = '#{column_name}'"
    val = sql.execAndReturnFirstDouble(var_val_query)
    if val.is_initialized
      result = OpenStudio::OptionalDouble.new(val.get)
    else
      puts("Cannot query: #{report_name} | #{report_for_string} | #{table_name} | #{row_name} | #{column_name}")
    end
    result
  end

  # --------------------------------------- #
  # supporting method
  # --------------------------------------- #
  # return dependent varible based on two independent variables from TableMultiVariableLookup
  # @param model [OpenStudio::Model::TableMultiVariableLookup] OpenStudio TableMultiVariableLookup object
  # @param ind_var_1 [Double] independent variable 1
  # @param ind_var_2 [Double] independent variable 2
  # @return [Double] dependent variable value
  def self.get_dep_var_from_lookup_table_with_two_ind_var(runner, lookup_table, input1, input2)
    if lookup_table.independentVariables.size == 2
      # Extract independent variable arrays
      ind_var_1 = lookup_table.independentVariables[0].values.to_a
      ind_var_2 = lookup_table.independentVariables[1].values.to_a
      dep_var = lookup_table.outputValues.to_a

      if ind_var_1.size * ind_var_2.size != dep_var.size
        runner.registerError("Table dimensions do not match output size for TableLookup object: #{lookup_table.name}")
        return false
      end

      # Clamp input1 to bounds
      if input1 < ind_var_1.first
        runner.registerWarning("input1 (#{input1}) below range, clamping to #{ind_var_1.first}")
        input1 = ind_var_1.first
      elsif input1 > ind_var_1.last
        runner.registerWarning("input1 (#{input1}) above range, clamping to #{ind_var_1.last}")
        input1 = ind_var_1.last
      end

      # Clamp input2 to bounds
      if input2 < ind_var_2.first
        runner.registerWarning("input2 (#{input2}) below range, clamping to #{ind_var_2.first}")
        input2 = ind_var_2.first
      elsif input2 > ind_var_2.last
        runner.registerWarning("input2 (#{input2}) above range, clamping to #{ind_var_2.last}")
        input2 = ind_var_2.last
      end

      # Find bounding indices for input1
      i1_upper = ind_var_1.index { |val| val >= input1 } || (ind_var_1.size - 1)
      i1_lower = [i1_upper - 1, 0].max

      # Find bounding indices for input2
      i2_upper = ind_var_2.index { |val| val >= input2 } || (ind_var_2.size - 1)
      i2_lower = [i2_upper - 1, 0].max

      x1 = ind_var_1[i1_lower]
      x2 = ind_var_1[i1_upper]
      y1 = ind_var_2[i2_lower]
      y2 = ind_var_2[i2_upper]

      # Get dependent variable values for bilinear interpolation
      v11 = dep_var[(i1_lower * ind_var_2.size) + i2_lower]  # (x1, y1)
      v12 = dep_var[(i1_lower * ind_var_2.size) + i2_upper]  # (x1, y2)
      v21 = dep_var[(i1_upper * ind_var_2.size) + i2_lower]  # (x2, y1)
      v22 = dep_var[(i1_upper * ind_var_2.size) + i2_upper]  # (x2, y2)

      # If exact match, return directly
      if input1 == x1 && input2 == y1
        return v11
      elsif input1 == x1 && input2 == y2
        return v12
      elsif input1 == x2 && input2 == y1
        return v21
      elsif input1 == x2 && input2 == y2
        return v22
      end

      # Handle edge cases where interpolation becomes linear
      dx = x2 - x1
      dy = y2 - y1
      return v11 if dx == 0 && dy == 0
      return v11 + ((v21 - v11) * (input1 - x1) / dx) if dy == 0
      return v11 + ((v12 - v11) * (input2 - y1) / dy) if dx == 0

      # Bilinear interpolation
      interpolated_value =
        (v11 * (x2 - input1) * (y2 - input2)) +
        (v21 * (input1 - x1) * (y2 - input2)) +
        (v12 * (x2 - input1) * (input2 - y1)) +
        (v22 * (input1 - x1) * (input2 - y1))

      interpolated_value /= (x2 - x1) * (y2 - y1)

      interpolated_value
    else
      runner.registerError('TableLookup object does not have exactly two independent variables.')
      false
    end
  end

  # --------------------------------------- #
  # supporting method
  # --------------------------------------- #
  # return a capacity modifier from a two-variable VRF performance curve
  # TableLookup curves (what model_add_curve builds on OpenStudio 3.7 and later) are interpolated with
  # get_dep_var_from_lookup_table_with_two_ind_var: Curve#evaluate is not implemented for TableLookup and returns -9999
  # @param runner [OpenStudio::Measure::OSRunner] runner
  # @param curve [OpenStudio::Model::Curve] capacity modifier curve
  # @param input1 [Double] indoor temperature in C (wet bulb for cooling, dry bulb for heating)
  # @param input2 [Double] outdoor dry bulb temperature in C
  # @return [Double, nil] the modifier, or nil if the curve cannot give a positive value
  def self.capacity_modifier_from_curve(runner, curve, input1, input2)
    value = if curve.to_TableLookup.is_initialized
              get_dep_var_from_lookup_table_with_two_ind_var(runner, curve.to_TableLookup.get, input1, input2)
            else
              curve.evaluate(input1, input2)
            end
    return nil unless value.is_a?(Numeric) && value.positive?

    value
  end

  # --------------------------------------- #
  # supporting method
  # check if air loop is evaporative cooler
  # --------------------------------------- #
  def air_loop_hvac_include_evaporative_cooler?(air_loop_hvac)
    air_loop_hvac.supplyComponents.each do |comp|
      return true if comp.to_EvaporativeCoolerDirectResearchSpecial.is_initialized
      return true if comp.to_EvaporativeCoolerIndirectResearchSpecial.is_initialized
    end
    false
  end

  # --------------------------------------- #
  # supporting method
  # check if air loop uses district energy
  # TODO: district heating is never recognized, so air loops with district heating are replaced unless they have district cooling:
  # OpenStudio calls the fuel type of the zones DistrictHeating, not DistrictHeatingWater
  # --------------------------------------- #
  def air_loop_hvac_served_by_district_energy?(air_loop_hvac)
    served_by_district_energy = false
    thermalzones = air_loop_hvac.thermalZones
    district_energy_types = []
    thermalzones.each do |thermalzone|
      zone_fuels = ''
      htg_fuels = thermalzone.heatingFuelTypes.map(&:valueName)
      if htg_fuels.include?('DistrictHeatingWater')
        zone_fuels = 'DistrictHeatingWater'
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

  # --------------------------------------- #
  # supporting method
  # check if air loop is served by DOAS
  # --------------------------------------- #
  def air_loop_hvac_served_by_doas?(air_loop_hvac)
    is_doas = false
    sizing_system = air_loop_hvac.sizingSystem
    is_doas = true if sizing_system.allOutdoorAirinCooling && sizing_system.allOutdoorAirinHeating
    is_doas
  end

  # --------------------------------------- #
  # supporting method
  # Return hash of flags for whether storey is conditioned and average ceiling z-coordinates of building storeys.
  # reference: https://github.com/NREL/openstudio-standards/blob/12bbfabf3962af05b8c267c1da54b8e3a89217a0/lib/openstudio-standards/standards/necb/ECMS/hvac_systems.rb#L99
  # --------------------------------------- #
  def get_storey_avg_clg_zcoords(model)
    storey_avg_clg_zcoords = {}
    model.getBuildingStorys.each do |storey|
      storey_avg_clg_zcoords[storey] = []
      storey_cond = false
      total_area = 0.0
      sum = 0.0
      storey.spaces.each do |space|
        # Determine if any of the spaces/zones of the storey are conditioned? If yes then the floor is considered to be conditioned
        if space.thermalZone.is_initialized
          zone = space.thermalZone.get
          if zone.thermostat.is_initialized && zone.thermostat.get.to_ThermostatSetpointDualSetpoint.is_initialized && (zone.thermostat.get.to_ThermostatSetpointDualSetpoint.get.heatingSetpointTemperatureSchedule.is_initialized ||
                 zone.thermostat.get.to_ThermostatSetpointDualSetpoint.get.coolingSetpointTemperatureSchedule.is_initialized)
            storey_cond = true
          end
        end
        # Find average height of z-coordinates of ceiling/roof of floor
        space.surfaces.each do |surf|
          if surf.surfaceType.to_s.upcase == 'ROOFCEILING'
            sum += (surf.centroid.z.to_f + space.zOrigin.to_f) * surf.grossArea.to_f
            total_area += surf.grossArea.to_f
          end
        end
      end
      storey_avg_clg_zcoords[storey] << storey_cond
      storey_avg_clg_zcoords[storey] << (sum / total_area)
    end

    storey_avg_clg_zcoords
  end

  # --------------------------------------- #
  # supporting method
  # Return x,y,z coordinates of the centroid of the roof of the storey
  # reference: https://github.com/NREL/openstudio-standards/blob/12bbfabf3962af05b8c267c1da54b8e3a89217a0/lib/openstudio-standards/standards/necb/ECMS/hvac_systems.rb#L188
  # --------------------------------------- #
  def get_roof_centroid_coords(storey)
    sum_x = 0.0
    sum_y = 0.0
    sum_z = 0.0
    total_area = 0.0
    cent_x = nil
    cent_y = nil
    cent_z = nil
    storey.spaces.each do |space|
      roof_surfaces = space.surfaces.select do |surf|
        (surf.surfaceType.to_s.upcase == 'ROOFCEILING') && (surf.outsideBoundaryCondition.to_s.upcase == 'OUTDOORS')
      end
      roof_surfaces.each do |surf|
        sum_x += (surf.centroid.x.to_f + space.xOrigin.to_f) * surf.grossArea.to_f
        sum_y += (surf.centroid.y.to_f + space.yOrigin.to_f) * surf.grossArea.to_f
        sum_z += (surf.centroid.z.to_f + space.zOrigin.to_f) * surf.grossArea.to_f
        total_area += surf.grossArea.to_f
      end
    end
    if total_area > 0.0
      cent_x = sum_x / total_area
      cent_y = sum_y / total_area
      cent_z = sum_z / total_area
    else
      OpenStudio.logFree(OpenStudio::Info, 'openstudiostandards.get_roof_centroid_coords',
                         'Did not find a roof on the top floor!')
    end

    [cent_x, cent_y, cent_z]
  end

  # --------------------------------------- #
  # supporting method
  # Return x,y,z coordinates of space centroid
  # reference: https://github.com/NREL/openstudio-standards/blob/12bbfabf3962af05b8c267c1da54b8e3a89217a0/lib/openstudio-standards/standards/necb/ECMS/hvac_systems.rb#L168
  # --------------------------------------- #
  def get_space_centroid_coords(space)
    total_area = 0.0
    sum_x = 0.0
    sum_y = 0.0
    sum_z = 0.0
    space.surfaces.each do |surf|
      total_area += surf.grossArea.to_f
      sum_x += (surf.centroid.x.to_f + space.xOrigin.to_f) * surf.grossArea.to_f
      sum_y += (surf.centroid.y.to_f + space.yOrigin.to_f) * surf.grossArea.to_f
      sum_z += (surf.centroid.z.to_f + space.zOrigin.to_f) * surf.grossArea.to_f
    end
    space_centroid_x = sum_x / total_area
    space_centroid_y = sum_y / total_area
    space_centroid_z = sum_z / total_area

    [space_centroid_x, space_centroid_y, space_centroid_z]
  end

  # --------------------------------------- #
  # supporting method
  # Return x,y,z coordinates of exterior wall with largest area on the lowest floor
  # TODO: this is the largest wall of the space that is last by name, not of the floor, and it raises an error for a space without one
  # reference: https://github.com/NREL/openstudio-standards/blob/12bbfabf3962af05b8c267c1da54b8e3a89217a0/lib/openstudio-standards/standards/necb/ECMS/hvac_systems.rb#L136
  # --------------------------------------- #
  def get_lowest_floor_ext_wall_centroid_coords(storeys_clg_zcoords)
    ext_wall = nil
    ext_wall_x = nil
    ext_wall_y = nil
    ext_wall_z = nil
    storeys_clg_zcoords.keys.each do |storey|
      max_area = 0.0
      sorted_spaces = storey.spaces.sort_by { |space| space.name.to_s }
      sorted_spaces.each do |space|
        ext_walls = space.surfaces.select do |surf|
          (surf.surfaceType.to_s.upcase == 'WALL') && (surf.outsideBoundaryCondition.to_s.upcase == 'OUTDOORS')
        end
        ext_walls = ext_walls.sort_by { |wall| wall.grossArea.to_f }
        next if ext_walls.empty? && (ext_walls.last.grossArea.to_f > max_area)

        max_area = ext_walls.last.grossArea.to_f
        ext_wall_x = ext_walls.last.centroid.x.to_f + space.xOrigin.to_f
        ext_wall_y = ext_walls.last.centroid.y.to_f + space.yOrigin.to_f
        ext_wall_z = ext_walls.last.centroid.z.to_f + space.zOrigin.to_f
        ext_wall = ext_walls.last
      end
      break if ext_wall
    end
    unless ext_wall
      OpenStudio.logFree(OpenStudio::Info, 'openstudiostandards.get_lowest_floor_ext_wall_centroid_coords',
                         'Did not find an exteior wall in the building!')
    end

    [ext_wall_x, ext_wall_y, ext_wall_z]
  end

  # --------------------------------------- #
  # supporting method
  # Determine maximum equivalent and net vertical pipe runs from a VRF outdoor unit to the indoor units of thermal zones
  # reference: https://github.com/NREL/openstudio-standards/blob/12bbfabf3962af05b8c267c1da54b8e3a89217a0/lib/openstudio-standards/standards/necb/ECMS/hvac_systems.rb#L218
  # --------------------------------------- #
  def get_max_vrf_pipe_lengths(model, thermal_zones)
    # Get and sort floors average ceilings z-coordinates hash
    storeys_clg_zcoords = get_storey_avg_clg_zcoords(model)
    storeys_clg_zcoords = storeys_clg_zcoords.sort_by do |_key, value|
      value[1]
    end.to_h # sort storeys hash based on ceiling/roof z-coordinate
    if storeys_clg_zcoords.values.last[0]
      # If the top floor is conditioned, then assume the top floor is not an attic floor and place the VRF outdoor unit at the roof centroid
      location_cent_x, location_cent_y, location_cent_z = get_roof_centroid_coords(storeys_clg_zcoords.keys.last)
      # puts("--- VRF outdoor unit location: roof (vertical height from ground = #{location_cent_z} m)")
    else
      # If the top floor is not conditioned, then assume it's an attic floor. In this case place the VRF outdoor unit next to the centroid
      # of the exterior wall with the largest area on the lowest floor.
      location_cent_x, location_cent_y, location_cent_z = get_lowest_floor_ext_wall_centroid_coords(storeys_clg_zcoords)
      # puts("--- VRF outdoor unit location: outside in the lowest floor (vertical height from ground = #{location_cent_z} m)")
    end
    # Initialize distances
    max_equiv_distance = 0.0
    max_vert_distance = 0.0
    min_vert_distance = 0.0
    thermal_zones.each do |thermal_zone|
      thermal_zone.spaces.each do |space|
        space_centroid_x, space_centroid_y, space_centroid_z = get_space_centroid_coords(space)
        # puts("--- VRF indoor unit location (#{space.name}): space_centroid_z = #{space_centroid_z} m")
        # Update max horizontal and vertical distances if needed
        equiv_distance = (location_cent_x.to_f - space_centroid_x.to_f).abs +
                         (location_cent_y.to_f - space_centroid_y.to_f).abs +
                         (location_cent_z.to_f - space_centroid_z.to_f).abs
        max_equiv_distance = equiv_distance if equiv_distance > max_equiv_distance
        pos_vert_distance = [space_centroid_z.to_f - location_cent_z.to_f, 0.0].max
        # puts("--- VRF indoor unit location (#{space.name}): pos_vert_distance = #{pos_vert_distance} m")
        max_vert_distance = pos_vert_distance if pos_vert_distance > max_vert_distance
        # puts("--- VRF indoor unit location (#{space.name}): max_vert_distance = #{max_vert_distance} m")
        neg_vert_distance = [space_centroid_z.to_f - location_cent_z.to_f, 0.0].min
        # puts("--- VRF indoor unit location (#{space.name}): neg_vert_distance = #{neg_vert_distance} m")
        min_vert_distance = neg_vert_distance if neg_vert_distance < min_vert_distance
        # puts("--- VRF indoor unit location (#{space.name}): min_vert_distance = #{min_vert_distance} m")
      end
    end
    max_net_vert_distance = max_vert_distance + min_vert_distance
    # puts("--- VRF outdoor unit location: max_net_vert_distance = #{max_net_vert_distance} m")
    [max_equiv_distance, max_net_vert_distance]
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    template = 'ComStock 90.1-2019'
    std = Standard.build(template)

    ######################################################
    # puts("### use the built-in error checking")
    ######################################################
    return false unless runner.validateUserArguments(arguments(model), user_arguments)

    ######################################################
    # puts('### obtain user inputs')
    ######################################################
    apply_measure = runner.getBoolArgumentValue('apply_measure', user_arguments)
    upsizing_allowance_pct = runner.getDoubleArgumentValue('upsizing_allowance_pct', user_arguments)

    ######################################################
    # puts('### check input argument values')
    ######################################################
    # TODO: the measure goes on and changes the model after this error
    runner.registerError('Upsizing allowance percentage cannot be a negative value.') if upsizing_allowance_pct < 0

    ######################################################
    # puts("### report initial condition of model")
    ######################################################
    runner.registerInitialCondition("The building started with #{model.getAirLoopHVACs.size} air loops and #{model.getPlantLoops.size} plant loops.")

    ######################################################
    # puts('### adding output variables (for debugging)')
    ######################################################
    # ov1 = OpenStudio::Model::OutputVariable.new('debugging_ov1', model)
    # ov1.setKeyValue('*')
    # ov1.setReportingFrequency('timestep')
    # ov1.setVariableName('VRF Heat Pump Cooling COP')

    # ov2 = OpenStudio::Model::OutputVariable.new('debugging_ov2', model)
    # ov2.setKeyValue('*')
    # ov2.setReportingFrequency('timestep')
    # ov2.setVariableName('VRF Heat Pump Heating COP')

    # ov3 = OpenStudio::Model::OutputVariable.new('debugging_ov3', model)
    # ov3.setKeyValue('*')
    # ov3.setReportingFrequency('timestep')
    # ov3.setVariableName('VRF Heat Pump COP')

    # ov4 = OpenStudio::Model::OutputVariable.new('debugging_ov4', model)
    # ov4.setKeyValue('*')
    # ov4.setReportingFrequency('timestep')
    # ov4.setVariableName('VRF Heat Pump Operating Mode')

    # ov5 = OpenStudio::Model::OutputVariable.new('debugging_ov5', model)
    # ov5.setKeyValue('*')
    # ov5.setReportingFrequency('timestep')
    # ov5.setVariableName('VRF Heat Pump Defrost Electricity Rate')

    # ov6 = OpenStudio::Model::OutputVariable.new('debugging_ov6', model)
    # ov6.setKeyValue('*')
    # ov6.setReportingFrequency('timestep')
    # ov6.setVariableName('VRF Heat Pump Heat Recovery Rate')

    # ov7 = OpenStudio::Model::OutputVariable.new("debugging_ov7",model)
    # ov7.setKeyValue("*")
    # ov7.setReportingFrequency("timestep")
    # ov7.setVariableName("Site Outdoor Air Drybulb Temperature")

    # ov8 = OpenStudio::Model::OutputVariable.new("debugging_ov8",model)
    # ov8.setKeyValue("*")
    # ov8.setReportingFrequency("timestep")
    # ov8.setVariableName("VRF Heat Pump Total Cooling Rate")

    # ov9 = OpenStudio::Model::OutputVariable.new("debugging_ov9",model)
    # ov9.setKeyValue("*")
    # ov9.setReportingFrequency("timestep")
    # ov9.setVariableName("VRF Heat Pump Total Heating Rate")

    # ov10 = OpenStudio::Model::OutputVariable.new("debugging_ov10",model)
    # ov10.setKeyValue("*")
    # ov10.setReportingFrequency("timestep")
    # ov10.setVariableName("VRF Heat Pump Part Load Ratio")

    # ov11 = OpenStudio::Model::OutputVariable.new("debugging_ov11",model)
    # ov11.setKeyValue("*")
    # ov11.setReportingFrequency("timestep")
    # ov11.setVariableName("VRF Heat Pump Terminal Unit Cooling Load Rate")

    # ov12 = OpenStudio::Model::OutputVariable.new("debugging_ov12",model)
    # ov12.setKeyValue("*")
    # ov12.setReportingFrequency("timestep")
    # ov12.setVariableName("VRF Heat Pump Terminal Unit Heating Load Rate")

    # ov13 = OpenStudio::Model::OutputVariable.new("debugging_ov13",model)
    # ov13.setKeyValue("*")
    # ov13.setReportingFrequency("timestep")
    # ov13.setVariableName("VRF Heat Pump Cooling Electricity Rate")

    # ov14 = OpenStudio::Model::OutputVariable.new("debugging_ov14",model)
    # ov14.setKeyValue("*")
    # ov14.setReportingFrequency("timestep")
    # ov14.setVariableName("VRF Heat Pump Heating Electricity Rate")

    # ov15 = OpenStudio::Model::OutputVariable.new("debugging_ov15",model)
    # ov15.setKeyValue("*")
    # ov15.setReportingFrequency("timestep")
    # ov15.setVariableName("VRF Heat Pump Cycling Ratio")

    # ov16 = OpenStudio::Model::OutputVariable.new("debugging_ov16",model)
    # ov16.setKeyValue("CEIRFT_Daikin_RELQ_100CR_120MBH")
    # ov16.setReportingFrequency("timestep")
    # ov16.setVariableName("Performance Curve Input Variable 1 Value")

    # ov17 = OpenStudio::Model::OutputVariable.new("debugging_ov17",model)
    # ov17.setKeyValue("CEIRFT_Daikin_RELQ_100CR_120MBH")
    # ov17.setReportingFrequency("timestep")
    # ov17.setVariableName("Performance Curve Input Variable 2 Value")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("CEIRFT_Daikin_RELQ_100CR_120MBH")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Performance Curve Output Value")

    # ov16 = OpenStudio::Model::OutputVariable.new("debugging_ov16",model)
    # ov16.setKeyValue("CCAPFT_Daikin_RELQ_100CR_120MBH")
    # ov16.setReportingFrequency("timestep")
    # ov16.setVariableName("Performance Curve Input Variable 1 Value")

    # ov17 = OpenStudio::Model::OutputVariable.new("debugging_ov17",model)
    # ov17.setKeyValue("CCAPFT_Daikin_RELQ_100CR_120MBH")
    # ov17.setReportingFrequency("timestep")
    # ov17.setVariableName("Performance Curve Input Variable 2 Value")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("CCAPFT_Daikin_RELQ_100CR_120MBH")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Performance Curve Output Value")

    # ov16 = OpenStudio::Model::OutputVariable.new("debugging_ov16",model)
    # ov16.setKeyValue("HEIRFT_Daikin_RELQ_100CR_120MBH")
    # ov16.setReportingFrequency("timestep")
    # ov16.setVariableName("Performance Curve Input Variable 1 Value")

    # ov17 = OpenStudio::Model::OutputVariable.new("debugging_ov17",model)
    # ov17.setKeyValue("HEIRFT_Daikin_RELQ_100CR_120MBH")
    # ov17.setReportingFrequency("timestep")
    # ov17.setVariableName("Performance Curve Input Variable 2 Value")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("HEIRFT_Daikin_RELQ_100CR_120MBH")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Performance Curve Output Value")

    # ov16 = OpenStudio::Model::OutputVariable.new("debugging_ov16",model)
    # ov16.setKeyValue("HCAPFT_Daikin_RELQ_100CR_120MBH")
    # ov16.setReportingFrequency("timestep")
    # ov16.setVariableName("Performance Curve Input Variable 1 Value")

    # ov17 = OpenStudio::Model::OutputVariable.new("debugging_ov17",model)
    # ov17.setKeyValue("HCAPFT_Daikin_RELQ_100CR_120MBH")
    # ov17.setReportingFrequency("timestep")
    # ov17.setVariableName("Performance Curve Input Variable 2 Value")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("HCAPFT_Daikin_RELQ_100CR_120MBH")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Performance Curve Output Value")

    # ov16 = OpenStudio::Model::OutputVariable.new("debugging_ov16",model)
    # ov16.setKeyValue("Curve Cubic 5")
    # ov16.setReportingFrequency("timestep")
    # ov16.setVariableName("Performance Curve Input Variable 1 Value")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("Curve Cubic 5")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Performance Curve Output Value")

    # ov16 = OpenStudio::Model::OutputVariable.new("debugging_ov16",model)
    # ov16.setKeyValue("Curve Cubic 7")
    # ov16.setReportingFrequency("timestep")
    # ov16.setVariableName("Performance Curve Input Variable 1 Value")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("Curve Cubic 7")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Performance Curve Output Value")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("Curve Biquadratic 5")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Performance Curve Output Value")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("*")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Zone VRF Air Terminal Total Heating Rate")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("*")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("Zone VRF Air Terminal Total Cooling Rate")

    # ov18 = OpenStudio::Model::OutputVariable.new("debugging_ov18",model)
    # ov18.setKeyValue("*")
    # ov18.setReportingFrequency("timestep")
    # ov18.setVariableName("VRF Heat Pump Runtime Fraction")

    ######################################################
    # puts('### applicability')
    ######################################################
    # applicability: don't apply measure if specified in input
    if apply_measure == false
      runner.registerAsNotApplicable('Measure is not applied based on user input.')
      return true
    end

    # applicability: building type that has large exhaust
    building_types_to_exclude = [
      # 'Rtl', # Retail - Single-Story Large
      # 'Rt3', # Retail - Multistory Large
      # 'RtS', # Retail - Small
      'RFF', # Restaurant - Fast-Food
      'RSD', # Restaurant - Sit-Down
      'Hsp', # Health/Medical - Hospital
      # 'RetailStandalone',
      # 'RetailStripmall',
      'QuickServiceRestaurant',
      'FullServiceRestaurant',
      'Hospital'
    ]
    building_types_to_exclude = building_types_to_exclude.map(&:downcase)
    model_building_type = nil
    if model.getBuilding.standardsBuildingType.is_initialized
      model_building_type = model.getBuilding.standardsBuildingType.get
    else
      # TODO: the measure returns true after this error
      runner.registerError('model.getBuilding.standardsBuildingType is empty.')
      return true
    end
    if building_types_to_exclude.include?(model_building_type.downcase)
      # puts("&&& applicability not passed due to building type (buildings with large exhaust): #{model_building_type}")
      runner.registerAsNotApplicable("applicability not passed due to building type (buildings with large exhaust): #{model_building_type}")
      return true
      # else puts("&&& applicability passed for building type: #{model_building_type}")
    end

    # applicability: floor area too large
    limit_floor_area_ft2 = 200_000
    total_area_m2 = model.building.get.floorArea.to_f
    total_area_ft2 = OpenStudio.convert(total_area_m2, 'm^2', 'ft^2').get
    if total_area_ft2 >= limit_floor_area_ft2
      # puts("&&& applicability not passed due to total floor area being too large: #{total_area_ft2.round(0)} sqft")
      runner.registerAsNotApplicable("applicability not passed due to total floor area being too large: #{total_area_ft2.round(0)} sqft")
      return true
      # else puts("&&& applicability passed for floor area: #{total_area_ft2.round(0)} sqft")
    end

    # applicability: HVAC type (RTUs and VAVs that do not leverage district heating/cooling)
    applicable_air_loops = []
    na_air_loops = []
    na_mz_thermal_zones = []
    applicability = []
    applicability_msgs = []
    applicability_msg = ''
    air_loop_hvacs = model.getAirLoopHVACs
    if air_loop_hvacs.empty?
      applicability_msg = 'this model does not have an air loop (so neither RTU nor VAV). so, skipping this model...'
      # puts("&&& #{applicability_msg}")
      applicability_msgs << applicability_msg
      applicability << false
      runner.registerAsNotApplicable(applicability_msg.to_s)
      return true
    else
      air_loop_hvacs.each do |air_loop_hvac|
        # puts("&&& this model has an air loop. checking air loop named #{air_loop_hvac.name}")

        # exclude if it is DOAS
        if air_loop_hvac_served_by_doas?(air_loop_hvac)
          # NOTE: is_doas as true seem to include not only DOAS but also residential AC based on testing with few samples
          applicability_msg = 'this air loop is either 100% outdoor air system or without outdoor air system. so, skipping this air loop system...'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << false
          na_air_loops << air_loop_hvac
          next
        end

        # exclude CRAC/CRAH loops and loops serving data center zones: a VRF terminal cannot carry a data
        # center's load (every such large office diverged in the 2026R1 run); na_air_loops zones keep their system
        serves_data_center = air_loop_hvac.thermalZones.any? do |thermal_zone|
          OpenstudioStandards::HVAC.respond_to?(:thermal_zone_data_center?) && OpenstudioStandards::HVAC.thermal_zone_data_center?(thermal_zone)
        end
        if serves_data_center || air_loop_hvac.name.to_s.match?(/\b(CRAC|CRAH)\b/i)
          applicability_msg = "this air loop (#{air_loop_hvac.name}) is a CRAC/CRAH serving a data center zone. so, skipping this air loop system..."
          applicability_msgs << applicability_msg
          applicability << false
          na_air_loops << air_loop_hvac
          next
        end
        # exclude if it is evaporative cooler
        if air_loop_hvac_include_evaporative_cooler?(air_loop_hvac)
          applicability_msg = 'this air loop is an evaporative cooler. so, skipping this air loop system...'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << false
          na_air_loops << air_loop_hvac
          next
        end

        # Skip air loops that already have DX heating (heat pumps)
        dx_heating = false
        air_loop_hvac.supplyComponents.each do |component|
          # check main airloop for DX heating
          obj_type = component.iddObjectType.valueName.to_s
          if ['Heating_DX'].any? { |word| obj_type.include?(word) }
            dx_heating = true
          # check unitary systems for DX heating
          elsif obj_type == 'OS_AirLoopHVAC_UnitarySystem'
            unitary_sys = component.to_AirLoopHVACUnitarySystem.get
            if unitary_sys.heatingCoil.is_initialized
              htg_coil = unitary_sys.heatingCoil.get.iddObjectType.valueName.to_s
              # check for DX heating coil
              next unless ['Heating_DX'].any? { |word| htg_coil.include?(word) }

              dx_heating = true
            end
          end
        end
        if dx_heating == true
          applicability_msg = 'this air loop is already served by a heat pump. so, skipping this air loop system...'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << false
          na_air_loops << air_loop_hvac
          next
        end

        # exclude if it is leveraging district systems
        if air_loop_hvac_served_by_district_energy?(air_loop_hvac)
          applicability_msg = 'this air loop is using district energy. so, skipping this air loop system...'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << false
          na_air_loops << air_loop_hvac
          next
        end

        # exclude if residential system or no outdoor air
        unless air_loop_hvac.airLoopHVACOutdoorAirSystem.is_initialized
          applicability_msg = 'this air loop uses a residential system with no outdoor air. so, skipping air loop system...'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << false
          na_air_loops << air_loop_hvac
          next
        end

        # check air loop thermal zones for applicability
        airloop_applicable_tz = []
        airloop_na_tz = []
        # air loops with non applicable thermal zones
        air_loop_hvac.thermalZones.sort.each do |tz|
          # skip food service zones
          if OpenstudioStandards::SpaceType.thermal_zone_serves_space_types?(tz, ['food preparation', 'dining'])
            airloop_na_tz << tz
          # skip non-conditioned thermal zones
          elsif !OpenstudioStandards::ThermalZone.thermal_zone_heated?(tz) && !OpenstudioStandards::ThermalZone.thermal_zone_cooled?(tz)
            airloop_na_tz << tz
          else
            airloop_applicable_tz << tz
          end
        end
        # skip airloop if no applicable thermal zones
        if airloop_applicable_tz.empty?
          applicability_msg = 'this air loop does not have any applicable thermal zones. so, skipping air loop system...'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << false
          na_air_loops << air_loop_hvac
          next
        end
        # find non applicable multizone thermal zones
        # these will need new single-zone system, so they need to be accounted for seperately
        if (air_loop_hvac.thermalZones.size > 1) & (!airloop_na_tz.empty?)
          # make sure multizone system is VAV
          if OpenstudioStandards::HVAC.air_loop_hvac_multizone_vav_system?(air_loop_hvac) && OpenstudioStandards::HVAC.air_loop_hvac_terminal_reheat?(air_loop_hvac)
            na_mz_thermal_zones += airloop_na_tz
          else
            applicability_msg = 'this air loop serves mutliple zones but neither RTU nor VAV/PVAV system. so, skipping this air loop system...'
            # puts("--- #{applicability_msg}")
            applicability_msgs << applicability_msg
            applicability << false
            na_air_loops << air_loop_hvac
            next
          end
        end

        # check applicability between RTU and VAV
        if air_loop_hvac.thermalZones.size == 1
          # RTU
          applicability_msg = 'this air loop represents RTU serving single zone and not using district energy systems'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << true
          applicable_air_loops << air_loop_hvac
        elsif OpenstudioStandards::HVAC.air_loop_hvac_multizone_vav_system?(air_loop_hvac) && OpenstudioStandards::HVAC.air_loop_hvac_terminal_reheat?(air_loop_hvac)
          # check for VAV
          applicability_msg = 'this air loop represents VAV system serving multiple zones and not using district energy systems'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << true
          applicable_air_loops << air_loop_hvac
        else
          applicability_msg = 'this air loop serves mutliple zones but neither RTU nor VAV/PVAV system. so, skipping this air loop system...'
          # puts("--- #{applicability_msg}")
          applicability_msgs << applicability_msg
          applicability << false
          na_air_loops << air_loop_hvac
          next
        end
      end
    end
    # check if building includes multiple types of HVAC systems
    if applicability_msgs.uniq.size == 1
      applicability_msg = applicability_msgs.uniq[0]
      runner.registerInfo("this building model includes single HVAC system type and the applicability result is as follows: #{applicability_msg}")
    else
      applicability_msg = 'this model includes multiple hvac system types'
      runner.registerInfo("this building model includes multiple types of HVAC systems and the applicability results are as follows: #{applicability_msgs}")
    end
    runner.registerValue('applicability_msg', applicability_msg)
    # determine final applicability
    if applicability.include?(true)
      runner.registerInfo('this building model is applicable for the upgrade')
    else
      runner.registerAsNotApplicable('this building model is not applicable for the upgrade')
      return true
    end

    # get applicable thermal zones from applicable air loops
    app_tz = []
    applicable_air_loops.each do |air_loop_hvac|
      air_loop_hvac.thermalZones.each do |tz|
        # skip nonapplicable thermal zones that are on applicable air loops
        next if na_mz_thermal_zones.include?(tz)

        app_tz << tz
      end
    end

    # reorganize applicable thermal zone for each floor
    applicable_thermalzone_per_floor = {}
    z_coord_all_floors = []
    # puts("&&& applicability: get z-coordinates for each floor")
    app_tz.each do |thermal_zone|
      thermal_zone.spaces.each do |space|
        bldgstory = space.buildingStory.get
        z_coord_all_floors << bldgstory.nominalZCoordinate.get
      end
    end
    z_coord_all_floors = z_coord_all_floors.uniq
    # puts("&&& applicability: initialize hash to store thermal zone per floor")
    z_coord_all_floors.each do |z_coord_floor|
      applicable_thermalzone_per_floor[z_coord_floor] = []
    end
    # puts("&&& applicability: add thermal zone in each floor to hash")
    app_tz.each do |thermal_zone|
      z_coords_space = []
      thermal_zone.spaces.each do |space|
        z_coord_space = space.buildingStory.get.nominalZCoordinate.get
        z_coords_space << z_coord_space
      end
      z_coords_space = z_coords_space.uniq
      if z_coords_space.size != 1
        # TODO: the measure goes on and changes the model after this error
        runner.registerError("Thermal zone (#{thermal_zone.name}) includes spaces across different floors. Cannot keep outdoor unit per each floor.")
      end
      if applicable_thermalzone_per_floor.key?(z_coords_space[0])
        applicable_thermalzone_per_floor[z_coords_space[0]] << thermal_zone
      end
    end

    # applicability: number of indoor units per outdoor unit
    max_number_indoor_units_per_outdoor_unit = 41 # hardcoded based on manufacturer engineering manual
    max_indoor_unit_count_per_outdoor_unit = 0
    applicable_thermalzone_per_floor.each do |_z_coord, zones|
      # puts("checking number of thermal zones on each floor: z-coord = #{z_coord}")
      # puts("total number of thermal zones: #{zones.size} ")
      max_indoor_unit_count_per_outdoor_unit = zones.size if zones.size > max_indoor_unit_count_per_outdoor_unit
    end
    if max_indoor_unit_count_per_outdoor_unit <= max_number_indoor_units_per_outdoor_unit
      runner.registerInfo('this building model is applicable for the upgrade in terms of indoor unit counts')
    else
      runner.registerAsNotApplicable("this building model is not applicable because the number of indoor units exceeds #{max_number_indoor_units_per_outdoor_unit} per an outdoor unit")
      return true
    end

    # determine heating fuel type for non applicable thermal zones on applicable multizone systems
    # this will determine heating fuel of new system for the non applicable thermal zone
    htg_type = 'Electricity'
    unless na_mz_thermal_zones.empty?
      # loop through reheat types - if gas is found, assume new system to non applicable thermal zone uses gas. Otherwise, assume electric
      model.getAirTerminalSingleDuctVAVReheats.each do |terminal|
        reheat_coil = terminal.reheatCoil
        if reheat_coil.to_CoilHeatingWater.is_initialized
          htg_type = 'NaturalGas'
        elsif reheat_coil.to_CoilHeatingGas.is_initialized
          htg_type = 'NaturalGas'
        end
      end
      model.getAirTerminalSingleDuctParallelPIUReheats.each do |terminal|
        reheat_coil = terminal.reheatCoil
        if reheat_coil.to_CoilHeatingWater.is_initialized
          htg_type = 'NaturalGas'
        elsif reheat_coil.to_CoilHeatingGas.is_initialized
          htg_type = 'NaturalGas'
        end
      end
    end

    ######################################################
    # puts("### replace the HVAC systems with VRF and DOAS")
    ######################################################
    # everything about the new systems is worked out before the model is changed
    names = names_that_stay(model, applicable_air_loops, app_tz + na_mz_thermal_zones)
    performance = outdoor_unit_performance(runner, std, names)
    return false if performance.nil?

    # get climate full string and classification (i.e. "5A")
    climate_zone = OpenstudioStandards::Weather.model_get_climate_zone(model)
    climate_zone_classification = climate_zone.split('-')[-1]

    # Zone equipment goes for applicable thermal zones or non-applicable mz thermal zones needing new equipment.
    # Plant loops go if they are no longer used, but for service water heating loops
    # TODO: a condenser loop stays while its chiller does, as when a fan coil is left on the chilled water. Before it was built from a
    # spec, this measure deleted the condenser loop then, for want of a coil on it, and the chiller became an air cooled one
    # TODO: no plant loop is removed if there is any non applicable air loop, also one that does not use plant loops
    plant_loops = na_air_loops.empty? ? model.getPlantLoops.sort.reject { |loop| OpenstudioStandards::HVAC.plant_loop_swh_loop?(loop) } : []
    specs = [removal_spec(applicable_air_loops, app_tz + na_mz_thermal_zones, plant_loops)]

    # the DOAS serves the zones that need outdoor air
    doas_zones = app_tz.select { |zone| OpenstudioStandards::ThermalZone.thermal_zone_get_outdoor_airflow_rate(zone) > 0 }
    specs << vrf_spec(model, applicable_thermalzone_per_floor, doas_zones, performance, names)
    doas_name = unused_name("#{app_tz.size} Zone DOAS", names)
    unless doas_zones.empty?
      # availability schedule of the DOAS
      sch_ruleset = OpenstudioStandards::ThermalZone.thermal_zones_get_occupancy_schedule(doas_zones, occupied_percentage_threshold: 0.05)
      specs << doas_spec(model, doas_name, doas_zones, sch_ruleset, climate_zone_classification, names)
    end

    # add PSZ HVAC system to non applicable zones that were on applicable multizone airloops
    # heating fuel is determined earlier in code based on prevelance of gas reheat (hot water or furnace)
    unless na_mz_thermal_zones.empty?
      # add new systems
      runner.registerInfo("Non-applicable thermal zones were found on applicable multizone system being replace with measure. These thermal zones will recieved new seperate RTU system with #{htg_type} heating. The heating fuel type is assumed to be electricity unless natural gas reheat was found on VAV reheat system.")
      specs << single_zone_unit_spec(model, na_mz_thermal_zones, htg_type)
    end

    begin
      # strict, so that a part of the spec that would have no effect is an error too. No trial build in a copy of the model: a measure
      # that fails stops the workflow, so the model need not be kept as it was. The efficiencies the spec gives, as those of fans, are
      # only the ones to start with, which the standard replaces after the sizing run, so they are not to be kept
      spec = specs.reduce { |merged, other| merged.merge(other) { |_section, entries, more| entries + more } }
      OpenstudioStandards::HVAC.apply_hvac(model, spec, strict: true, trial: false, keep_stated: false)
    rescue ArgumentError => e
      runner.registerError("Could not replace the HVAC systems: #{e.message}")
      return false
    end

    ######################################################
    # puts("### regular sizing")
    ######################################################
    # run sizing
    std.model_apply_prm_sizing_parameters(model)
    if std.model_run_sizing_run(model, "#{Dir.pwd}/SR1") == false
      runner.registerError('Sizing run did not succeed, cannot apply HVAC efficiencies.')
      log_messages_to_runner(runner, true)
      return false
    end

    ######################################################
    # upsizing allowance
    ######################################################
    if upsizing_allowance_pct > 0.0

      # get sql (for extracting sizing information)
      sql = model.sqlFile
      if sql.empty?
        runner.registerError('Cannot find last sql file.')
        return false
      end
      sql = sql.get if sql.is_initialized

      # loop through each outdoor unit
      # TODO: this is every unit in the model, so one that was there before is upsized too
      model.getAirConditionerVariableRefrigerantFlows.each do |ou|
        # puts("### ####################################")
        # puts("### OU name = #{ou.name}")
        capacity_outdoor_unit_new = 0
        ou.terminals.each do |iu|
          # get coil from indoor unit
          coil_cooling = iu.coolingCoil.get
          coil_heating = iu.heatingCoil.get
          if coil_cooling.to_CoilCoolingDXVariableRefrigerantFlow.is_initialized
            coil_cooling = coil_cooling.to_CoilCoolingDXVariableRefrigerantFlow.get
          else
            runner.registerError('cannot get CoilCoolingDXVariableRefrigerantFlow object')
          end
          if coil_heating.to_CoilHeatingDXVariableRefrigerantFlow.is_initialized
            coil_heating = coil_heating.to_CoilHeatingDXVariableRefrigerantFlow.get
          else
            runner.registerError('cannot get CoilHeatingDXVariableRefrigerantFlow object')
          end
          # puts("--- ------------------------------------")
          # puts("--- IU cooling coil name = #{coil_cooling.name}")
          row_name_cooling = coil_cooling.name.to_s.upcase
          row_name_heating = coil_heating.name.to_s.upcase

          # get design_cooling_load
          column_name = 'Zone Sensible Heat Gain at Ideal Loads Peak'
          design_cooling_load = get_tabular_data(model, sql, 'CoilSizingDetails', 'Entire Facility', 'Coils',
                                                 row_name_cooling, column_name).to_f
          # puts("--- #{coil_cooling.name} | design_cooling_load = #{design_cooling_load} W")

          # get design cooling temperature
          column_name = 'Outdoor Air Drybulb at Ideal Loads Peak'
          design_cooling_temp = get_tabular_data(model, sql, 'CoilSizingDetails', 'Entire Facility', 'Coils',
                                                 row_name_cooling, column_name).to_f
          # puts("--- #{coil_cooling.name} | design_cooling_temp = #{design_cooling_temp} C")

          # get design_heating_load
          column_name = 'Zone Sensible Heat Gain at Ideal Loads Peak'
          design_heating_load = get_tabular_data(model, sql, 'CoilSizingDetails', 'Entire Facility', 'Coils',
                                                 row_name_heating, column_name).to_f
          # puts("--- #{coil_cooling.name} | design_heating_load = #{design_heating_load} W")

          # get design heating temperature
          column_name = 'Outdoor Air Drybulb at Ideal Loads Peak'
          design_heating_temp = get_tabular_data(model, sql, 'CoilSizingDetails', 'Entire Facility', 'Coils',
                                                 row_name_heating, column_name).to_f
          # puts("--- #{coil_cooling.name} | design_heating_temp = #{design_heating_temp} C")

          # get capacity_original_rated
          column_name = 'Coil Final Gross Total Capacity'
          capacity_original_rated = get_tabular_data(model, sql, 'CoilSizingDetails', 'Entire Facility', 'Coils',
                                                     row_name_cooling, column_name).to_f
          # puts("--- #{coil_cooling.name} | capacity_original_rated = #{capacity_original_rated} W")

          # get capacity modifier curves
          capacity_modifier_curve_cooling = ou.coolingCapacityRatioModifierFunctionofLowTemperatureCurve.get
          capacity_modifier_curve_heating = ou.heatingCapacityRatioModifierFunctionofLowTemperatureCurve.get
          # puts("--- #{coil_cooling.name} | capacity_modifier_curve_cooling = #{capacity_modifier_curve_cooling.name}")
          # puts("--- #{coil_cooling.name} | capacity_modifier_curve_heating = #{capacity_modifier_curve_heating.name}")

          # get capacity modifiers at the design outdoor temperatures (67 F indoor wet bulb for cooling, 70 F indoor
          # dry bulb for heating); the curves are TableLookup objects, which Curve#evaluate cannot read (-9999)
          capacity_modifier_cooling = HvacVrfHrDoas.capacity_modifier_from_curve(
            runner, capacity_modifier_curve_cooling, OpenStudio.convert(67.0, 'F', 'C').get, design_cooling_temp
          )
          capacity_modifier_heating = HvacVrfHrDoas.capacity_modifier_from_curve(
            runner, capacity_modifier_curve_heating, OpenStudio.convert(70.0, 'F', 'C').get, design_heating_temp
          )
          # puts("--- #{coil_cooling.name} | capacity_modifier_cooling = #{capacity_modifier_cooling}")
          # puts("--- #{coil_cooling.name} | capacity_modifier_heating = #{capacity_modifier_heating}")
          if capacity_modifier_cooling.nil? || capacity_modifier_heating.nil?
            runner.registerWarning("Cannot evaluate the capacity modifier curves of #{ou.name}, " \
                                   "so #{coil_cooling.name} is not upsized.")
            capacity_outdoor_unit_new += capacity_original_rated
            next
          end

          # get rated capacities based on design loads
          rated_cooling_capacity_based_on_design_load = design_cooling_load / capacity_modifier_cooling
          rated_heating_capacity_based_on_design_load = design_heating_load / capacity_modifier_heating
          # puts("--- #{coil_cooling.name} | rated_cooling_capacity_based_on_design_load = #{rated_cooling_capacity_based_on_design_load} W")
          # puts("--- #{coil_cooling.name} | rated_heating_capacity_based_on_design_load = #{rated_heating_capacity_based_on_design_load} W")

          # skip upsizing if indoor unit is not expected as heating dominant
          if rated_heating_capacity_based_on_design_load <= rated_cooling_capacity_based_on_design_load
            # puts("--- #{coil_cooling.name} | this indoor unit is not expected as heating dominant, so skipping for upsizing.")
            capacity_outdoor_unit_new += capacity_original_rated
            next
          end

          # get design_air_flow_rate_m_3_per_sec
          column_name = 'Coil Air Volume Flow Rate at Ideal Loads Peak'
          design_air_flow_rate_m_3_per_sec = get_tabular_data(model, sql, 'CoilSizingDetails', 'Entire Facility',
                                                              'Coils', row_name_cooling, column_name).to_f
          # puts("--- #{coil_cooling.name} | design_air_flow_rate_m_3_per_sec = #{design_air_flow_rate_m_3_per_sec} m3/s")

          # get fan_heat_gain
          column_name = 'Supply Fan Air Heat Gain at Ideal Loads Peak'
          fan_heat_gain = get_tabular_data(model, sql, 'CoilSizingDetails', 'Entire Facility', 'Coils',
                                           row_name_cooling, column_name).to_f
          # puts("--- #{coil_cooling.name} | fan_heat_gain = #{fan_heat_gain} W")

          # get rated_capacity_modifier
          column_name = 'Coil Off-Rating Capacity Modifier at Ideal Loads Peak'
          rated_capacity_modifier = get_tabular_data(model, sql, 'CoilSizingDetails', 'Entire Facility', 'Coils',
                                                     row_name_cooling, column_name).to_f
          # puts("--- #{coil_cooling.name} | rated_capacity_modifier = #{rated_capacity_modifier}")
          unless rated_capacity_modifier.positive? && capacity_original_rated.positive?
            runner.registerWarning("Sizing run has no rated capacity or off-rating modifier for #{coil_cooling.name}, " \
                                   'so it is not upsized.')
            capacity_outdoor_unit_new += capacity_original_rated
            next
          end

          # get capacity_upsized_rated
          capacity_upsized_rated = capacity_original_rated * (1 + (upsizing_allowance_pct / 100.0))
          # puts("--- #{coil_cooling.name} | capacity_upsized_rated = #{capacity_upsized_rated} W")

          # get design capacity from upsized rated capacity
          capacity_upsized_design = capacity_upsized_rated * rated_capacity_modifier
          # puts("--- #{coil_cooling.name} | capacity_upsized_design = #{capacity_upsized_design}")
          capacity_upsized_design_wo_fan_heat_gain = capacity_upsized_design - fan_heat_gain
          # puts("--- #{coil_cooling.name} | capacity_upsized_design_wo_fan_heat_gain = #{capacity_upsized_design_wo_fan_heat_gain}")

          # check design capacity against design heating load
          if capacity_upsized_design_wo_fan_heat_gain > design_heating_load
            capacity_final_design = design_heating_load
            # puts("--- #{coil_cooling.name} | upsized design load (#{capacity_upsized_design_wo_fan_heat_gain.round(0)} W) larger than actual design heating load (#{design_heating_load.round(0)} W)")
          else
            capacity_final_design = capacity_upsized_design_wo_fan_heat_gain
          end
          # puts("--- #{coil_cooling.name} | capacity_final_design = #{capacity_final_design}")

          # get final upsized rated capacity
          capacity_final_rated = capacity_final_design + fan_heat_gain
          capacity_final_rated /= rated_capacity_modifier
          if capacity_final_rated < capacity_original_rated
            # puts("--- #{coil_cooling.name} | recalculation of rated capacity (#{capacity_final_rated.round(0)} W) is less than original rated capacity (#{capacity_original_rated.round(0)} W)")
            capacity_final_rated = capacity_original_rated
          end
          # puts("--- #{coil_cooling.name} | capacity_final_rated = #{capacity_final_rated}")

          # get CFM/ton
          design_air_flow_rate_cfm = design_air_flow_rate_m_3_per_sec * 2118.88
          # puts("--- #{coil_cooling.name} | design_air_flow_rate_cfm = #{design_air_flow_rate_cfm} CFM")
          capacity_upsized_rated_ton = capacity_final_rated * 0.000284345
          # puts("--- #{coil_cooling.name} | capacity_upsized_rated_ton = #{capacity_upsized_rated_ton} ton")
          cfm_per_ton = design_air_flow_rate_cfm / capacity_upsized_rated_ton
          # puts("--- #{coil_cooling.name} | cfm_per_ton = #{cfm_per_ton}")

          # adjust indoor unit flow rate if CFM/ton is out of bound between 300 and 450 CFM/ton
          if cfm_per_ton < 300.0
            # puts("--- #{coil_cooling.name} | CFM/ton minimum limit violated. Adjusting air flow rate to match with minimum limit.")
            new_air_flow_rate_cfm = 300 * capacity_upsized_rated_ton
            # puts("--- #{coil_cooling.name} | indoor unit air flow adjusted match with minimum limit = #{new_air_flow_rate_cfm} CFM")
          elsif cfm_per_ton > 450
            # puts("--- #{coil_cooling.name} | CFM/ton maximum limit violated. Adjusting air flow rate to match with maximum limit.")
            new_air_flow_rate_cfm = 450 * capacity_upsized_rated_ton
            # puts("--- #{coil_cooling.name} | indoor unit air flow adjusted match with maximum limit = #{new_air_flow_rate_cfm} CFM")
          else
            new_air_flow_rate_cfm = design_air_flow_rate_cfm
          end
          new_air_flow_rate_m_3_per_s = new_air_flow_rate_cfm / 2118.88

          # override new specifications: rated air flow rate for cooling coil
          if coil_cooling.ratedAirFlowRate.is_initialized
            # puts("--- #{coil_cooling.name} | indoor unit cooling air flow rate before = #{coil_cooling.ratedAirFlowRate} m3/s")
          elsif coil_cooling.autosizedRatedAirFlowRate.is_initialized
            # puts("--- #{coil_cooling.name} | indoor unit cooling air flow rate before = #{coil_cooling.autosizedRatedAirFlowRate} m3/s")
          else
            runner.registerError('Cannot find rated air flow rate for cooling.')
          end
          coil_cooling.setRatedAirFlowRate(new_air_flow_rate_m_3_per_s)
          # puts("--- #{coil_cooling.name} | indoor unit cooling air flow rate after = #{coil_cooling.ratedAirFlowRate} m3/s")

          # override new specifications: rated air flow rate for heating coil
          if coil_heating.ratedAirFlowRate.is_initialized
            # puts("--- #{coil_heating.name} | indoor unit heating air flow rate before = #{coil_heating.ratedAirFlowRate} m3/s")
          elsif coil_heating.autosizedRatedAirFlowRate.is_initialized
            # puts("--- #{coil_heating.name} | indoor unit heating air flow rate before = #{coil_heating.autosizedRatedAirFlowRate} m3/s")
          else
            runner.registerError('Cannot find rated air flow rate for heating.')
          end
          coil_heating.setRatedAirFlowRate(new_air_flow_rate_m_3_per_s)
          # puts("--- #{coil_heating.name} | indoor unit heating air flow rate after = #{coil_heating.ratedAirFlowRate} m3/s")

          # override new specifications: rated capacity for cooling
          if coil_cooling.ratedTotalCoolingCapacity.is_initialized
            # puts("--- #{coil_cooling.name} | indoor unit cooling capacity before = #{coil_cooling.ratedTotalCoolingCapacity} W")
          elsif coil_cooling.autosizedRatedTotalCoolingCapacity.is_initialized
            # puts("--- #{coil_cooling.name} | indoor unit cooling capacity before = #{coil_cooling.autosizedRatedTotalCoolingCapacity} W")
          else
            runner.registerError('Cannot find rated capacity for cooling.')
          end
          coil_cooling.setRatedTotalCoolingCapacity(capacity_final_rated)
          # puts("--- #{coil_cooling.name} | indoor unit cooling capacity after = #{coil_cooling.ratedTotalCoolingCapacity} W")

          # override new specifications: rated capacity for heating
          if coil_heating.ratedTotalHeatingCapacity.is_initialized
            # puts("--- #{coil_heating.name} | indoor unit heating capacity before = #{coil_heating.ratedTotalHeatingCapacity} W")
          elsif coil_heating.autosizedRatedTotalHeatingCapacity.is_initialized
            # puts("--- #{coil_heating.name} | indoor unit heating capacity before = #{coil_heating.autosizedRatedTotalHeatingCapacity} W")
          else
            runner.registerError('Cannot find rated capacity for heating.')
          end
          coil_heating.setRatedTotalHeatingCapacity(capacity_final_rated)
          # puts("--- #{coil_heating.name} | indoor unit heating capacity after = #{coil_heating.ratedTotalHeatingCapacity} W")

          # add final indoor unit capacity for calculating outdoor unit capacity
          capacity_outdoor_unit_new += capacity_final_rated
        end

        # override outdoor unit capacity
        # puts("### ------------------------------------")
        runner.registerInfo("### #{ou.name} | outdoor unit cooling capacity before = #{ou.autosizedGrossRatedTotalCoolingCapacity} W")
        ou.setGrossRatedTotalCoolingCapacity(capacity_outdoor_unit_new)
        runner.registerInfo("### #{ou.name} | outdoor unit cooling capacity after = #{ou.grossRatedTotalCoolingCapacity} W")
        runner.registerInfo("### #{ou.name} | outdoor unit heating capacity before = #{ou.autosizedGrossRatedHeatingCapacity} W")
        ou.setGrossRatedHeatingCapacity(capacity_outdoor_unit_new)
        runner.registerInfo("### #{ou.name} | outdoor unit heating capacity after = #{ou.grossRatedHeatingCapacity} W")
      end
    else
      runner.registerInfo("upsizing allowance set to #{upsizing_allowance_pct}% so skipping upsizing.")
    end

    ######################################################
    # puts("### Update DOAS efficiencies based on sizing run")
    ######################################################
    model.getAirLoopHVACs.sort.each do |air_loop_hvac|
      next unless air_loop_hvac.name.to_s == doas_name

      # set fan and cooling efficiencies with sizing run data
      air_loop_hvac.supplyComponents.each do |component|
        if component.to_CoilCoolingDXSingleSpeed.is_initialized
          doas_clg_coil = component.to_CoilCoolingDXSingleSpeed.get
          std.coil_cooling_dx_single_speed_apply_efficiency_and_curves(doas_clg_coil, {})
        elsif component.to_CoilCoolingDXTwoSpeed.is_initialized
          doas_clg_coil = component.to_CoilCoolingDXTwoSpeed.get
          std.coil_cooling_dx_two_speed_apply_efficiency_and_curves(doas_clg_coil, {})
        elsif component.to_FanOnOff.is_initialized
          doas_sf = component.to_FanOnOff.get
          std.prototype_fan_apply_prototype_fan_efficiency(doas_sf)
        elsif component.to_FanConstantVolume.is_initialized
          doas_sf = component.to_FanConstantVolume.get
          std.prototype_fan_apply_prototype_fan_efficiency(doas_sf)
        end
      end
    end

    #####################################################
    # puts("### update equipment efficiencies for non-applicable thermal zones getting new airloops")
    #####################################################
    model.getAirLoopHVACs.each do |air_loop_hvac|
      # determine applicability based on thermal zone
      # only non-applicable thermal zones that were broken off from multizone systems
      # should be included here
      thermal_zones = air_loop_hvac.thermalZones
      next unless thermal_zones.size == 1

      thermal_zone = thermal_zones[0]
      next unless na_mz_thermal_zones.include?(thermal_zone)

      # puts("air_loop_hvac: #{air_loop_hvac.name}")

      # # set availability schedule for DOAS
      # # get schedule for DOAS and add system
      # sch_ruleset = OpenstudioStandards::ThermalZone.thermal_zones_get_occupancy_schedule(thermal_zones=thermal_zones,
      #                                                       occupied_percentage_threshold:0.05)
      # # set air loop availability controls and night cycle manager, after oa system added
      # air_loop_hvac.setAvailabilitySchedule(sch_ruleset)
      # air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.setMinimumOutdoorAirSchedule(sch_ruleset)
      # air_loop_hvac.setNightCycleControlType('CycleOnAny')

      # apply efficiencies
      runner.registerInfo("Applying standard efficiencies to new (Non applicable) airloop #{air_loop_hvac.name}")
      std.air_loop_hvac_apply_standard_controls(air_loop_hvac, climate_zone)
      # set fan and cooling efficiencies with sizing run data
      air_loop_hvac.supplyComponents.each do |component|
        if component.to_CoilCoolingDXSingleSpeed.is_initialized
          clg_coil = component.to_CoilCoolingDXSingleSpeed.get
          std.coil_cooling_dx_single_speed_apply_efficiency_and_curves(clg_coil, {})
        elsif component.to_CoilCoolingDXTwoSpeed.is_initialized
          clg_coil = component.to_CoilCoolingDXTwoSpeed.get
          std.coil_cooling_dx_two_speed_apply_efficiency_and_curves(clg_coil, {})
        elsif component.to_FanOnOff.is_initialized
          sf = component.to_FanOnOff.get
          std.prototype_fan_apply_prototype_fan_efficiency(sf)
        elsif component.to_FanConstantVolume.is_initialized
          sf = component.to_FanConstantVolume.get
          std.prototype_fan_apply_prototype_fan_efficiency(sf)
        elsif component.to_AirLoopHVACUnitarySystem.is_initialized
          # unitary systems
          unitary_sys = component.to_AirLoopHVACUnitarySystem.get
          if unitary_sys.coolingCoil.is_initialized
            clg_coil = unitary_sys.coolingCoil.get
            if clg_coil.to_CoilCoolingDXSingleSpeed.is_initialized
              clg_coil = clg_coil.to_CoilCoolingDXSingleSpeed.get
              std.coil_cooling_dx_single_speed_apply_efficiency_and_curves(clg_coil, {})
            elsif clg_coil.to_CoilCoolingDXTwoSpeed.is_initialized
              clg_coil = clg_coil.to_CoilCoolingDXTwoSpeed.get
              std.coil_cooling_dx_two_speed_apply_efficiency_and_curves(clg_coil, {})
            end
          # TODO: the fan only gets the efficiency of the standard if the unit has no cooling coil, and each of these has one
          elsif unitary_sys.supplyFan.is_initialized
            sf = unitary_sys.supplyFan.get
            if sf.to_FanOnOff.is_initialized
              sf = sf.to_FanOnOff.get
              std.prototype_fan_apply_prototype_fan_efficiency(sf)
            elsif sf.to_FanConstantVolume.is_initialized
              sf = sf.to_FanConstantVolume.get
              std.prototype_fan_apply_prototype_fan_efficiency(sf)
            end
          end
        end
      end
    end

    ######################################################
    # puts("### update COPs based on capacity sizing results")
    ######################################################
    total_cooling_capacity_w = 0
    total_heating_capacity_w = 0
    # TODO: this is every unit in the model, so one that was there before gets these COPs too, and is counted as added
    counts_vrf = model.getAirConditionerVariableRefrigerantFlows.size
    model.getAirConditionerVariableRefrigerantFlows.each do |vrf_outdoor_unit|
      # update cooling COP based on sized cooling capacity
      if vrf_outdoor_unit.ratedTotalCoolingCapacity.is_initialized
        cooling_capacity_w = vrf_outdoor_unit.ratedTotalCoolingCapacity.get
        total_cooling_capacity_w += vrf_outdoor_unit.ratedTotalCoolingCapacity.get
      elsif vrf_outdoor_unit.autosizedRatedTotalCoolingCapacity.is_initialized
        cooling_capacity_w = vrf_outdoor_unit.autosizedRatedTotalCoolingCapacity.get
        total_cooling_capacity_w += vrf_outdoor_unit.autosizedRatedTotalCoolingCapacity.get
      else
        runner.registerWarning("For #{vrf_outdoor_unit.name} capacity is not available, total cooling capacity of vrf system will be incorrect when applying standard.")
      end
      cop_cooling = ((-0.000022 * cooling_capacity_w.to_f) + 5.520555).round(3)
      cop_cooling = cop_cooling.clamp(3.974, 5.197)
      vrf_outdoor_unit.setGrossRatedCoolingCOP(cop_cooling)
      # puts("&&& VRF outdoor unit (#{vrf_outdoor_unit.name}): COP for cooling updated to #{cop_cooling} based on sized cooling capacity of #{cooling_capacity_w.round(0)}")

      # update heating COP based on sized heating capacity
      if vrf_outdoor_unit.ratedTotalHeatingCapacity.is_initialized
        heating_capacity_w = vrf_outdoor_unit.ratedTotalHeatingCapacity.get
        total_heating_capacity_w += vrf_outdoor_unit.ratedTotalHeatingCapacity.get
      elsif vrf_outdoor_unit.autosizedRatedTotalHeatingCapacity.is_initialized
        heating_capacity_w = vrf_outdoor_unit.autosizedRatedTotalHeatingCapacity.get
        total_heating_capacity_w += vrf_outdoor_unit.autosizedRatedTotalHeatingCapacity.get
      else
        runner.registerWarning("For #{vrf_outdoor_unit.name} capacity is not available, total heating capacity of vrf system will be incorrect when applying standard.")
      end
      cop_heating = ((-0.000009 * heating_capacity_w.to_f) + 4.829407).round(3)
      cop_heating = cop_heating.clamp(4.079, 4.655)
      vrf_outdoor_unit.setRatedHeatingCOP(cop_heating)
      # puts("&&& VRF outdoor unit (#{vrf_outdoor_unit.name}): COP for heating updated to #{cop_heating} based on sized heating capacity of #{heating_capacity_w.round(0)}")
    end

    ######################################################
    # puts("### report final condition of model")
    ######################################################
    total_cooling_capacity_btuh = OpenStudio.convert(total_cooling_capacity_w, 'W', 'Btu/hr').get
    total_cooling_capacity_tons = total_cooling_capacity_btuh / 12_000
    total_heating_capacity_btuh = OpenStudio.convert(total_heating_capacity_w, 'W', 'Btu/hr').get
    total_heating_capacity_mbh = total_heating_capacity_btuh / 1_000
    runner.registerFinalCondition("Added #{counts_vrf} VRF outdoor units to model serving #{app_tz.size} zones with #{total_cooling_capacity_tons.round(1)} tons of total cooling capacity and #{total_heating_capacity_mbh.round(1)} MBH of total heating capacity.")

    true
  end
end

# register the measure to be used by the application
HvacVrfHrDoas.new.registerWithApplication
