# insert your copyright here

# see the URL below for information on how to write OpenStudio measures
# http://nrel.github.io/OpenStudio-user-documentation/reference/measure_writing_guide/

# dependencies
require 'comstock-typical'

# start the measure
class FanStaticPressureReset < OpenStudio::Measure::ModelMeasure
  # human readable name
  def name
    # Measure name should be the title case of the class name.
    'Fan Static Pressure Reset'
  end

  # human readable description
  def description
    'This measure reflects the effects of a duct static pressure reset in a VAV fan.'
  end

  # human readable description of modeling approach
  def modeler_description
    'This measure reflects the effects of a duct static pressure reset in a VAV fan by altering the fan curve.'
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
        else
          next
        end
      end
    end
    false # if no VAV terminals found on the air loop
  end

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

  def air_loop_doas?(air_loop_hvac)
    is_doas = false
    sizing_system = air_loop_hvac.sizingSystem
    if sizing_system.allOutdoorAirinCooling && sizing_system.allOutdoorAirinHeating && (air_loop_res?(air_loop_hvac) == false) && (air_loop_hvac.name.to_s.include?('DOAS') || air_loop_hvac.name.to_s.include?('doas'))
      is_doas = true
    end
    is_doas
  end

  # define the arguments that the user will input
  def arguments(_model)
    OpenStudio::Measure::OSArgumentVector.new
  end

  # Coefficients of fan curve with "good" static pressure reset
  SP_RESET_FAN_COEFF = [0.040759894, 0.08804497, -0.07292612, 0.943739823].freeze

  # The HVAC creator spec that gives fans the curve of a static pressure reset. See OpenstudioStandards::HVAC.apply_hvac, and
  # docs/HVACCreator.md of comstock-typical, for what it can hold.
  #
  # The curve of this name in the library (curve_type 'Multi Zone VAV with Static Pressure Setpoint Reset') has the same
  # coefficients, but also sets the flow below which the fan power stops falling, which this measure leaves as it is.
  #
  # @param fans [Array<OpenStudio::Model::FanVariableVolume>] the fans, which this only reads
  # @return [Hash] the spec
  def upgrade_spec(fans)
    # a fan keeps its fifth coefficient, which the measure does not set
    by_fifth_coefficient = fans.group_by { |fan| fan.fanPowerCoefficient5.is_initialized ? fan.fanPowerCoefficient5.get : 0.0 }
    { retrofit_info: by_fifth_coefficient.map do |fifth_coefficient, alike|
      { operation: 'change', select: { what: 'component', type: 'FanVariableVolume', name: alike.map(&:nameString) },
        set: { obj_type: 'FanVariableVolume', fan_power_coefficients: SP_RESET_FAN_COEFF + [fifth_coefficient] } }
    end }
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments) # Do **NOT** remove this line

    # Create a hash for air loops
    overall_sel_air_loops = []

    # allowable tolerance for comparison
    e = [0.01, 0.01, 0.01, 0.01]

    model.getAirLoopHVACs.sort.each do |air_loop_hvac|
      if (air_loop_hvac.thermalZones.length == 1) || air_loop_res?(air_loop_hvac) || air_loop_evaporative_cooler?(air_loop_hvac) || air_loop_doas?(air_loop_hvac)
        next
      end

      # skip based on residential being in name, or if a DOAS
      sizing_system = air_loop_hvac.sizingSystem
      if air_loop_hvac.name.to_s.include?('residential') || air_loop_hvac.name.to_s.include?('Residential') || (sizing_system.allOutdoorAirinCooling && sizing_system.allOutdoorAirinHeating)
        next
      end
      # skip non-VAV systems
      next if !['VAV', 'PVAV'].any? { |word| air_loop_hvac.name.get.include?(word) } && !vav_terminals?(air_loop_hvac)


      overall_sel_air_loops << air_loop_hvac
    end

    # register na if no applicable air loops
    if overall_sel_air_loops.length == 0
      runner.registerAsNotApplicable('No applicable air loops found in model')
      return true
    end

    # find the fans to change
    fans = []
    has_reset = false
    overall_sel_air_loops.sort.each do |air_loop_hvac|
      sup_fan = air_loop_hvac.supplyFan
      next unless sup_fan.is_initialized

      sup_fan = sup_fan.get
      next unless sup_fan.to_FanVariableVolume.is_initialized

      sup_fan = sup_fan.to_FanVariableVolume.get

      existing_coeff = [sup_fan.fanPowerCoefficient1, sup_fan.fanPowerCoefficient2,
                        sup_fan.fanPowerCoefficient3, sup_fan.fanPowerCoefficient4]
      unless existing_coeff.all?(&:is_initialized)
        runner.registerError("Fan '#{sup_fan.name}' of air loop '#{air_loop_hvac.name}' has no fan power coefficients.")
        return false
      end

      diff = SP_RESET_FAN_COEFF.zip(existing_coeff).map { |a, b| a - b.get }
      # Check if fan curve coefficients already match values emulating SP reset
      if diff.map(&:abs).zip(e).all? { |a, b| a < b } # difference less than the tolerance
        # TODO: the air loops after this one are not looked at, and the measure reports not applicable even when it changes the
        # fans of the ones before it. Kept as it is because correcting it changes results
        has_reset = true
        break
      end

      fans << sup_fan
    end

    unless fans.empty?
      begin
        OpenstudioStandards::HVAC.apply_hvac(model, upgrade_spec(fans), strict: true, trial: false)
      rescue ArgumentError => e
        runner.registerError("Could not change the fan curves: #{e.message}")
        return false
      end
    end

    runner.registerAsNotApplicable('Fan curve already represents an SP reset.') if has_reset

    true
  end
end

# register the measure to be used by the application
FanStaticPressureReset.new.registerWithApplication
