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
class HVACDCV < OpenStudio::Measure::ModelMeasure
  # human readable name
  def name
    # Measure name should be the title case of the class name.
    return 'HVAC DCV'
  end

  # human readable description
  def description
    return 'Add demand control ventilation to an HVAC system.'
  end

  # human readable description of modeling approach
  def modeler_description
    return 'Add demand control ventilation to variable volume HVAC systems. Requires that the design specification outdoor air objects have some part of the ventilation be specified as per person. Also requires that if zone hvac equipment is present, it takes load priority over the venilation system.'
  end

  # define the arguments that the user will input
  def arguments(model)
    args = OpenStudio::Measure::OSArgumentVector.new

    return args
  end

  # Space types this measure leaves alone, in the typical (all-level) space type vocabulary.
  # These are ventilation-driven or use no per-person ventilation rate. A level-1 name covers every
  # qualified variant ('food preparation' includes the school kitchens). Prototype space type names
  # ('Kitchen', 'PatRoom', 'IT_Room') resolve to the same names through the prototype space type
  # crosswalk, so this list reads both model vintages. The prototype list's 'Entry' (now 'lobby') and
  # 'BioHazard' (now 'storage') are not carried over: the typical names cover far more than they did.
  SPACE_TYPES_NO_DCV = [
    'food preparation',
    'patient room',
    'laboratory',
    'exam/treatment',
    'operating room',
    'emergency room',
    'physical therapy',
    'datacenter/high ite',
    'datacenter/low ite',
    'corridor',
    'electrical/mechanical',
    'restroom',
    'dining',
    'locker room',
    'stairwell'
  ].freeze

  # why other measures' DCV options skip a building or air loop, in the words this measure uses
  INELIGIBILITY_TEXT = {
    hotel: 'hotels are not eligible for DCV',
    restaurant: 'restaurants are not eligible for DCV',
    no_outdoor_air: 'the air loop has no outdoor air system',
    doas: 'the air loop is a constant volume DOAS',
    existing_dcv: 'DCV is already enabled',
    ineligible_space_types: 'the air loop serves only space types this measure excludes'
  }.freeze

  # Why the building is outside this measure (:hotel, :restaurant), or nil
  def self.building_ineligibility(model)
    if model.getBuilding.name.to_s.include?('hotel') || model.getBuilding.name.to_s.include?('Hotel') || model.getBuilding.name.to_s.include?('Htl') || model.getBuilding.name.to_s.include?('Mtl')
      :hotel
    elsif ((model.getBuilding.name.to_s.include?('restaurant') || model.getBuilding.name.to_s.include?('Restaurant') || model.getBuilding.name.to_s.include?('RSD') || model.getBuilding.name.to_s.include?('RFF'))) && !(model.getBuilding.name.to_s.include?('Strip') || model.getBuilding.name.to_s.include?('strip'))
      :restaurant
    end
  end

  # Why an air loop cannot take DCV (:no_outdoor_air, :doas, :existing_dcv, :ineligible_space_types), or nil
  def self.air_loop_ineligibility(air_loop_hvac)
    return :no_outdoor_air if air_loop_hvac.airLoopHVACOutdoorAirSystem.empty?
    return :doas if air_loop_hvac.sizingSystem.typeofLoadtoSizeOn == 'VentilationRequirement'

    controller_mv = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.controllerMechanicalVentilation
    return :existing_dcv if controller_mv.demandControlledVentilation
    return :ineligible_space_types unless air_loop_hvac.thermalZones.any? { |zone| zone.spaces.any? { |space| !OpenstudioStandards::SpaceType.space_matches?(space, SPACE_TYPES_NO_DCV) } }

    nil
  end

  # Enable DCV on one air loop as this measure does: per-person outdoor air where the spaces need it, the outdoor air
  # controller minimum zeroed, and the zone-sum controller switched back on (hardsize_model can switch it off)
  #
  # @param std [Standard] not used; kept for the measures that call this
  def self.enable_dcv(model, air_loop_hvac, _std, runner)
    # strict, so that a part of the spec that would have no effect is an error too. No trial build in a copy of the model: a measure
    # that fails stops the workflow, so the model need not be kept as it was
    OpenstudioStandards::HVAC.apply_hvac(model, dcv_spec(model, [air_loop_hvac], runner), strict: true, trial: false)
  end

  # The HVAC creator spec that enables DCV on air loops. See OpenstudioStandards::HVAC.apply_hvac, and
  # docs/HVACCreator.md of comstock-typical, for what it can hold.
  #
  # @param model [OpenStudio::Model::Model] the model, which this only reads
  # @param air_loops [Array<OpenStudio::Model::AirLoopHVAC>] the air loops
  # @return [Hash] the spec
  def self.dcv_spec(model, air_loops, runner)
    {
      air_system_info: [
        { existing: true, select: { what: 'air_loop', name: air_loops.map { |air_loop_hvac| air_loop_hvac.name.to_s } },
          oa_control: { ventilation: { dcv: true, min_oa_flow_m3s: 0.0, controller_mv_sch_name: 'AlwaysOn' } } }
      ],
      retrofit_info: outdoor_air_operations(model, air_loops, runner)
    }
  end

  # The operations that give the spaces of air loops the outdoor air rates DCV needs. Spaces share their design
  # specification outdoor air objects, so the rates are worked out for each object, going through the spaces that use it
  # in turn: once one of them has given it a per-person and a per-area rate, the others leave it alone.
  #
  # @return [Array<Hash>] retrofit_info entries
  def self.outdoor_air_operations(model, air_loops, runner)
    rates = {}
    air_loops.each do |air_loop_hvac|
      air_loop_hvac.thermalZones.sort.each do |zone|
        zone.spaces.each do |space|
          dsn_oa = space.designSpecificationOutdoorAir
          next if dsn_oa.empty?

          dsn_oa = dsn_oa.get
          rate = rates[dsn_oa.handle.to_s] ||= { per_person: dsn_oa.outdoorAirFlowperPerson, per_area: dsn_oa.outdoorAirFlowperFloorArea }
          rate.update(dcv_outdoor_air_rates(space, rate[:per_person], rate[:per_area], runner))
        end
      end
    end

    # every space that uses the object, on whichever air loop, so that the object itself is changed
    users = model.getSpaces.select { |space| space.designSpecificationOutdoorAir.is_initialized }.group_by { |space| space.designSpecificationOutdoorAir.get.handle.to_s }
    rates.map do |handle, rate|
      { operation: 'change', select: { what: 'space', name: users[handle].map { |space| space.name.to_s } },
        set: { outdoor_air: { method: 'Sum', per_person_m3s: rate[:per_person], per_area_m3s_per_m2: rate[:per_area] } } }
    end
  end

  # The outdoor air rates a space needs for DCV, which add up to what it has
  #
  # @param per_person [Float] the outdoor air per person it has, in m3/s
  # @param per_area [Float] the outdoor air per floor area it has, in m3/s-m2
  # @return [Hash] per_person and per_area; empty when they stay as they are
  def self.dcv_outdoor_air_rates(space, per_person, per_area, runner)
    # Sum up the total OA from all sources
    people_per_m2 = space.peoplePerFloorArea
    tot_oa_per_m2 = (people_per_m2 * per_person) + per_area

    # if space is ineligible type, convert all OA to per-area to avoid DCV being applied
    if OpenstudioStandards::SpaceType.space_matches?(space, SPACE_TYPES_NO_DCV) && !per_person.zero?
      runner.registerInfo("Space '#{space.name}' is an ineligable space type but is on an air loop that serves other DCV-eligible spaces. Converting all outdoor air to per-area.")
      return { per_person: 0.0, per_area: tot_oa_per_m2 }
    end

    # if both per-area and per-person are present, does not need to be modified
    return {} if !per_person.zero? && !per_area.zero?

    # if both are zero, skip space
    if per_person.zero? && per_area.zero?
      runner.registerInfo("Space '#{space.name}' has 0 outdoor air per-person and per-area rates. DCV may be still be applied to this air loop, but it will not function on this space.")
      return {}
    end

    # if per-person or per-area values are zero, set to 10 cfm / person and allocate the rest to per-area
    runner.registerInfo("Space '#{space.name}' #{per_person.zero? ? 'per-person' : 'per-area'} outdoor air rate is 0. Using a minimum of 10 cfm / person and assigning the remaining space outdoor air requirement to per-area.")
    default_per_person = OpenStudio.convert(10, 'ft^3/min', 'm^3/s').get
    remaining_oa_per_m2 = tot_oa_per_m2 - (people_per_m2 * default_per_person)
    return { per_person: default_per_person, per_area: remaining_oa_per_m2 } if remaining_oa_per_m2 > 0

    number_of_people = space.numberOfPeople * space.multiplier
    tot_oa_cfm = OpenStudio.convert(tot_oa_per_m2 * space.floorArea * space.multiplier, 'm^3/s', 'cfm').get
    runner.registerInfo("Space '#{space.name}' has #{number_of_people.round(1)} people which corresponds to a ventilation minimum requirement of #{(number_of_people * 10).round(0)} cfm at 10 cfm / person, but total zone outdoor air is only #{tot_oa_cfm.round(0)} cfm. Setting all outdoor air as per-person.")
    { per_person: tot_oa_per_m2 / people_per_m2, per_area: 0.0 }
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # use the built-in error checking
    if !runner.validateUserArguments(arguments(model), user_arguments)
      return false
    end

    case HVACDCV.building_ineligibility(model)
    when :hotel
      runner.registerAsNotApplicable("Model building type '#{model.getBuilding.name}' is a hotel and not eligable for DCV. This measure is not applicable.")
      return true
    when :restaurant
      runner.registerAsNotApplicable("Model building type '#{model.getBuilding.name}' is a restaurant and not eligable for DCV. This measure is not applicable.")
      return true
    end

    no_outdoor_air_loops = 0
    no_per_person_rates_loops = 0
    constant_volume_doas_loops = 0
    existing_dcv_loops = 0
    ervs = 0
    ineligible_space_types = 0
    selected_air_loops = []
    model.getAirLoopHVACs.each do |air_loop_hvac|
      reason = HVACDCV.air_loop_ineligibility(air_loop_hvac)
      case reason
      when :no_outdoor_air
        no_outdoor_air_loops += 1
        runner.registerInfo("Air loop '#{air_loop_hvac.name}' does not have outdoor air and cannot have demand control ventilation.")
        next
      when :doas
        constant_volume_doas_loops += 1
        runner.registerInfo("Air loop '#{air_loop_hvac.name}' is a constant volume DOAS system and cannot have demand control ventilation.")
        next
      end

      # Check for ERV. If the air loop has an ERV, air loop is not applicable for DCV measure.
      erv_components = []
      air_loop_hvac.oaComponents.each do |component|
        component_name = component.name.to_s
        next if component_name.include? 'Node'

        if component_name.include? 'ERV'
          erv_components << component
        end
      end

      if erv_components.any?
        runner.registerInfo("Air loop '#{air_loop_hvac.name}' has an ERV. DCV will not be applied.")
        ervs += 1
        # next
      end

      case reason
      when :existing_dcv
        existing_dcv_loops += 1
        runner.registerInfo("Air loop '#{air_loop_hvac.name}' already has demand control ventilation enabled.")
        next
      when :ineligible_space_types
        runner.registerInfo("Air loop '#{air_loop_hvac.name}' serves only ineligible space types. DCV will not be applied.")
        ineligible_space_types += 1
        next
      end

      runner.registerInfo("Air loop '#{air_loop_hvac.name}' does not have existing demand control ventilation.  This measure will enable it.")
      selected_air_loops << air_loop_hvac
    end

    # report initial condition of model
    runner.registerInitialCondition("Out of #{model.getAirLoopHVACs.size} air loops, #{no_outdoor_air_loops} do not have outdoor air, #{no_per_person_rates_loops} have a zone without per-person OA rates, #{constant_volume_doas_loops} are constant volume DOAS systems, #{ervs} have ERVs, #{ineligible_space_types} serve ineligible space types, and #{existing_dcv_loops} already have demand control ventilation enabled, leaving #{selected_air_loops.size} eligible for demand control ventilation.")

    if selected_air_loops.empty?
      runner.registerAsNotApplicable('Model does not contain air loops eligible for enabling demand control ventilation.')
      return true
    end

    # enable DCV on selected air loops
    begin
      OpenstudioStandards::HVAC.apply_hvac(model, HVACDCV.dcv_spec(model, selected_air_loops, runner), strict: true, trial: false)
    rescue ArgumentError => e
      runner.registerError("Could not enable demand control ventilation: #{e.message}")
      return false
    end

    # report final condition of model
    runner.registerFinalCondition("Enabled DCV for #{selected_air_loops.size} air loops in the model.")

    return true
  end
end

# register the measure to be used by the application
HVACDCV.new.registerWithApplication
