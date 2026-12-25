# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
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

# Author: Korbaga Woldekidan
# Date: Nov 2022 - Dec 2022

# References:
# EnergyPlus InputOutput Reference, Sections:
# https://www.nrcan.gc.ca/sites/nrcan/files/canmetenergy/pdf/ASHP%20Sizing%20and%20Selection%20Guide%20(EN).pdf

# start the measure
class ReplaceBoilerWithHeatPump < OpenStudio::Measure::ModelMeasure
  require 'comstock-typical'

  # human readable name
  def name
    # Measure name should be the title case of the class name.
    return 'replace_boiler_by_heatpump'
  end

  # human readable description
  def description
    'This measure replaces an exising natural gas boiler by an air source heat pump. An electric resister element or the existing boiler could be used as a back up heater. The heat pump could be sized to handle the entire heating load or a percentage of the heating load with a back up system handling the rest. '
  end

  # human readable description of modeling approach
  def modeler_description
    return 'This measure replaces an exising natural gas boiler by an air source heat pump. An electric resister element or the existing boiler could be used as a back up heater. The heat pump could be sized to handle the entire heating load or a percentage of the heating load with a back up system handling the rest.'
  end

  # define the arguments that the user will input
  def arguments(model)
    args = OpenStudio::Measure::OSArgumentVector.new

    # create argument for keeping the hot water loop temperature setpoint
    keep_setpoint = OpenStudio::Measure::OSArgument.makeBoolArgument('keep_setpoint', true)
    keep_setpoint.setDisplayName('Keep existing hot water loop setpoint?')
    keep_setpoint.setDescription('')
    keep_setpoint.setDefaultValue(false)
    args << keep_setpoint

    hw_setpoint_f = OpenStudio::Measure::OSArgument.makeDoubleArgument('hw_setpoint_F', true)
    hw_setpoint_f.setDisplayName('Set hot water setpoint [F]')
    hw_setpoint_f.setDescription('Applicable only if user chooses to change the existing hot water setpoint')
    hw_setpoint_f.setDefaultValue(140)
    args << hw_setpoint_f

    # create argument for removal of existing water heater tanks on selected loop
    autosize_hc = OpenStudio::Measure::OSArgument.makeBoolArgument('autosize_hc', true)
    autosize_hc.setDisplayName('Autosize heating coils?')
    autosize_hc.setDescription('Applicable only if user chooses to change the hot water setpoint')
    autosize_hc.setDefaultValue(true)
    args << autosize_hc

    # Checkig for ng bilers and their capacity in the Hot Water loop
    wh_cap = []
    loops = model.getPlantLoops
    loops.each do |l|
      if l.name.get.to_s == 'Hot Water Loop'
        l.supplyComponents.each do |supply_comp|
          if supply_comp.to_BoilerHotWater.is_initialized
            wheater = supply_comp.to_BoilerHotWater.get
            if wheater.nominalCapacity.is_initialized
              wh_cap << wheater.nominalCapacity.get.to_f
            elsif wheater.isNominalCapacityAutosized
              wh_cap << wheater.autosizedNominalCapacity.to_f
            else
              wh_cap << 0.0
            end
          end
        end
      else
        wh_cap << 0.0
      end
    end

    # winter design day temperature for heat pump sizinig
    hd_temps = []
    dds = model.getDesignDays
    dds.each do |dd|
      dt = dd.dayType
      dt_name = dd.name.get
      if dt.include?('WinterDesignDay') && dt_name.include?('99.6% Condns DB')
        hd_temps << dd.maximumDryBulbTemperature.to_f # heating design day temperature
      end
    end
    if hd_temps.empty?
      hd_temp = 0 # assign a design day temperature of 0oC if heating design day temperature is not found in the model
    else
      hd_temp = hd_temps[0]
    end
    hd_temp_f = OpenStudio.convert(hd_temp, 'C', 'F').get

    # create argument for sizing method
    sizing_method = OpenStudio::Measure::OSArgument.makeChoiceArgument('sizing_method', ['Percentage of Peak Load', 'Outdoor Air Temperature'], true)
    sizing_method.setDisplayName('Select heat pump water heater sizing method')
    sizing_method.setDescription('')
    sizing_method.setDefaultValue('Outdoor Air Temperature')
    args << sizing_method

    # estimate default sizing percentage at 17oF(-8.6oC), recommended oat for heat pump sizing in colder climates
    # TODO: wh_cap has a 0 for each other loop, and the order of the loops of a model is not fixed. So the default is 70 when another
    # loop comes first, and the percentage for the boiler when the hot water loop does
    if wh_cap[0].nil? || wh_cap[0] == 0
      def_percentage = 70.0
    else
      tar_cap = [(15.56 - -8.6) * wh_cap[0] / (15.56 - hd_temp), wh_cap[0]].min
      def_percentage = ((tar_cap / wh_cap[0]) * 100).round(1)
    end

    hp_sizing_temp = OpenStudio::Measure::OSArgument.makeDoubleArgument('hp_sizing_temp', true)
    hp_sizing_temp.setDisplayName('HP Sizing Temperature[F]')
    hp_sizing_temp.setDescription('Applicable only if "Based on Outdoor Temperature" is selected for the sizing method')
    # sizing will be done by the max of either the winter design temp or 17oF, recommended oat for heat pump sizing in colder climates
    hp_sizing_temp.setDefaultValue([17, hd_temp_f.round(1)].max)
    args << hp_sizing_temp

    hp_sizing_per = OpenStudio::Measure::OSArgument.makeDoubleArgument('hp_sizing_per', true)
    hp_sizing_per.setDisplayName('HP Sizing Percentage[%]')
    hp_sizing_per.setDescription('Applicable only if "Percentage of Peak Load" is selected for the sizing method')
    hp_sizing_per.setDefaultValue(def_percentage)
    args << hp_sizing_per

    # max design heat pump capacity at the design condistion. Default is 1500MBH (439kW) based on Trane Ascend air-to-water heat pump series
    hp_des_cap = OpenStudio::Measure::OSArgument.makeDoubleArgument('hp_des_cap', true)
    hp_des_cap.setDisplayName('Rated ASHP heating capacity per unit [kW]')
    hp_des_cap.setDescription('')
    hp_des_cap.setDefaultValue(40.0)
    args << hp_des_cap

    # create argument for backup heater
    bu_type = OpenStudio::Measure::OSArgument.makeChoiceArgument('bu_type', ['Existing Boiler', 'New Electric Resistance Heater'], true)
    bu_type.setDisplayName('Select backup heater')
    bu_type.setDescription('')
    bu_type.setDefaultValue('Existing Boiler')
    args << bu_type

    # set a heat pump cut-off tempeerature
    hpwh_cutoff_t = OpenStudio::Measure::OSArgument.makeDoubleArgument('hpwh_cutoff_T', true)
    hpwh_cutoff_t.setDisplayName('Set the heat pump cutoff temperature [F]')
    hpwh_cutoff_t.setDescription('')
    hpwh_cutoff_t.setDefaultValue(-5.0)
    args << hpwh_cutoff_t

    # reset outdoor air condition for the heat pump
    hpwh_design_oat = OpenStudio::Measure::OSArgument.makeDoubleArgument('hpwh_Design_OAT', true)
    hpwh_design_oat.setDisplayName('Set the heat pump design outdoor air temperature to base the performance data [F]')
    hpwh_design_oat.setDescription('')
    hpwh_design_oat.setDefaultValue(47.0)
    args << hpwh_design_oat

    # create argument for heat pump rated cop
    cop = OpenStudio::Measure::OSArgument.makeDoubleArgument('cop', true)
    cop.setDisplayName('Set heat pump rated COP (heating)')
    cop.setDescription('Applicaeble if Custom Performance Data is selected')
    cop.setDefaultValue(2.85)
    args << cop

    args
  end

  # performance of the heat pumps, as functions of the leaving hot water and the outdoor air temperature (C)
  HEAT_PUMP_CAPACITY = [0.883027485, -0.001651307, 1.44E-05, 0.018333846, 3.63958E-05, -2.0405E-05].freeze
  HEAT_PUMP_INPUT_RATIO = [0.841776467, 0.006485039, -8.68E-06, -0.027367731, 0.000187536, 0.000108196].freeze
  # and of the part load ratio
  HEAT_PUMP_PART_LOAD = [1.25, -0.25, 0].freeze

  # outdoor air temperature at which a building needs no heat (60 F)
  NO_LOAD_OAT_C = 15.56

  # @return [Array<OpenStudio::Model::BoilerHotWater>] the natural gas boilers on the hot water loop
  def gas_boilers(model)
    # TODO: the loop is found by this one name. Buildings whose hot water loop has another are not applicable
    loops = model.getPlantLoops.select { |plant_loop| plant_loop.nameString == 'Hot Water Loop' }
    boilers = loops.flat_map { |plant_loop| plant_loop.supplyComponents.filter_map { |component| component.to_BoilerHotWater.get if component.to_BoilerHotWater.is_initialized } }
    boilers.select { |boiler| boiler.fuelType.to_s == 'NaturalGas' }
  end

  # The setpoint managers of the hot water loop, which the upgrade gives another schedule.
  #
  # @return [Array<OpenStudio::Model::SetpointManagerScheduled>, nil] nil after registering an error
  def scheduled_setpoint_managers(runner, hot_water_loop)
    managers = hot_water_loop.supplyOutletNode.setpointManagers
    other = managers.reject { |manager| manager.to_SetpointManagerScheduled.is_initialized }
    return managers.map { |manager| manager.to_SetpointManagerScheduled.get } if other.empty?

    runner.registerError("The setpoint of #{hot_water_loop.name} is not on a schedule (#{other.map(&:nameString).join(', ')}), cannot apply this measure.")
    nil
  end

  # The hot water temperature a loop has.
  #
  # @return [Float, nil] the temperature (C), or nil after registering an error
  def existing_setpoint_c(runner, hot_water_loop, setpoint_managers)
    ruleset = setpoint_managers.empty? ? nil : setpoint_managers.first.schedule.to_ScheduleRuleset
    if ruleset.nil? || ruleset.empty?
      runner.registerError("The setpoint of #{hot_water_loop.name} is not a schedule ruleset, cannot keep it.")
      return nil
    end

    # TODO: a setpoint that changes over the day or the year becomes constant at the first value of the default day
    ruleset.get.defaultDaySchedule.values[0].to_f
  end

  # @return [Array<OpenStudio::Model::PlantLoop>] the loops whose coils the new setpoint is for
  def hot_water_loops(model)
    # TODO: a loop that only has 'Hot Water Loop' in its name gets the design temperature, and its coils the rating, of a setpoint
    # that the measure does not give it
    model.getPlantLoops.select { |plant_loop| plant_loop.nameString.include?('Hot Water Loop') && plant_loop.sizingPlant.loopType.include?('Heating') }
  end

  # The heat pumps for a boiler. This registers how it gets to them.
  #
  # @param boiler [OpenStudio::Model::BoilerHotWater] the boiler
  # @param hw_setpoint_c [Float] hot water temperature
  # @param options [Hash] the measure's arguments
  # @param unit_w [Float] rated capacity of a heat pump
  # @return [Hash, nil] the number of units and the capacity_w of each, or nil after registering an error
  def heat_pumps_for(runner, model, boiler, hw_setpoint_c, options, unit_w)
    # getting winter design day temperature for heat pump sizing application
    design_temps = model.getDesignDays.select { |day| day.dayType.include?('WinterDesignDay') && day.nameString.include?('99.6% Condns DB') }.map { |day| day.maximumDryBulbTemperature.to_f }
    design_temps.each { |temp| runner.registerInfo("Winter design day temperature is  #{temp} oC") }
    runner.registerInfo('Winter design day temperature not found in the model. A default value of 32oF(0oC) is used') if design_temps.empty?
    hd_temp = design_temps.empty? ? 0 : design_temps[0]

    if boiler.nominalCapacity.empty?
      runner.registerError("For #{boiler.name} capacity is not available, cannot apply this measure.")
      return nil
    end
    cap_blr = boiler.nominalCapacity.get.to_f

    # estimation of target heat pump capacity
    if options[:sizing_method].include? 'Percentage of Peak Load'
      target_capacity = (options[:hp_sizing_per] / 100) * cap_blr
      # outdoor temperaute corresponding to the target capacity
      target_capacity_oat = NO_LOAD_OAT_C - (target_capacity * (NO_LOAD_OAT_C - hd_temp) / cap_blr)
    else
      target_capacity = (NO_LOAD_OAT_C - options[:hp_sizing_temp_c]) * cap_blr / (NO_LOAD_OAT_C - hd_temp)
      target_capacity_oat = options[:hp_sizing_temp_c] # outdoor temperaute corresponding to the target capacity
    end

    # update the target capacity oat if it is below the heat pump cut off temperature
    cutoff_c = options[:cutoff_c]
    if target_capacity_oat < cutoff_c
      runner.registerInfo("The target outdoor temperature for sizing #{target_capacity_oat.round(2)} oC is lower than the cutoff point #{cutoff_c.round(2)}oC. Sizing will be done based on the cut-off temperature. Only the backup heater will be used below the cut-off temperature.")
      target_capacity_oat = cutoff_c
      target_capacity = (NO_LOAD_OAT_C - cutoff_c) * cap_blr / (NO_LOAD_OAT_C - hd_temp)
    end

    # update the target capacity oat if it is below the heating design temperature
    if target_capacity_oat < hd_temp
      runner.registerInfo("The target outdoor temperature for sizing #{target_capacity_oat.round(2)} oC is lower than heating design temperatuure #{hd_temp.round(2)}oC. Sizing will be done based on the heating design temperature")
      target_capacity_oat = hd_temp
      target_capacity = (NO_LOAD_OAT_C - hd_temp) * cap_blr / (NO_LOAD_OAT_C - hd_temp)
    end

    # performance cuve output at the target oat and hot water setpoint
    # TODO: the curve is 1 near 47 F outdoor air. It stays so when hpwh_Design_OAT says that the capacity is rated at another temperature
    constant, x, x2, y, y2, xy = HEAT_PUMP_CAPACITY
    capft_target_oat = constant +
                       (x * hw_setpoint_c) +
                       (x2 * (hw_setpoint_c**2)) +
                       (y * target_capacity_oat) +
                       (y2 * (target_capacity_oat**2)) +
                       (xy * target_capacity_oat * hw_setpoint_c)

    # heat pump design capacity at the rated OAT, on which the performance curve values are based, with the derating for defrost
    rated_capacity = target_capacity / capft_target_oat
    rated_capacity /= defrost_derate_factor(options[:design_oat_f])

    # Register info
    runner.registerInfo("Boiler capacity is equal to #{cap_blr} W.")
    runner.registerInfo("outdoor temperature corresponding to the target capacity is #{target_capacity_oat} ")
    runner.registerInfo("The rated heat pump capacity at the design condition is #{rated_capacity} W.")
    runner.registerInfo("Target heat pump capacity at the sizing OAT is #{target_capacity} W.")
    runner.registerInfo("cutoff outdoor air temp is #{cutoff_c} ")

    # a sizing or cutoff temperature above that at which there is no load, or a share of 0%, leaves nothing for a heat pump to do
    unless rated_capacity.finite? && rated_capacity.positive?
      runner.registerError("There is no load to size the heat pumps of #{boiler.name} for: the building is taken to need no heat above #{NO_LOAD_OAT_C} oC outdoors. Check the sizing and the cutoff temperature, or the percentage of the peak load.")
      return nil
    end

    # total number of heat pumps needed. One that is enough has the capacity needed.
    # TODO: several have the capacity of a whole unit each, so together up to a unit more than needed
    units = (rated_capacity / unit_w).ceil
    { units: units, capacity_w: units == 1 ? rated_capacity : unit_w }
  end

  # The share of its capacity a heat pump has left after defrosting.
  # ref https://www.trane.com/content/dam/Trane/Commercial/global/products-systems/equipment/chillers/air-cooled/ascend/SYS-APG003A-EN_04252022.pdf
  #
  # TODO: this gets the outdoor air temperature the capacity is rated at, and not the one the heat pumps are sized at, where the
  # coil ices: at the default of 47 F it is 0.98 and not the 0.89 of 17 F. It also jumps at 35 F, from 0.954 to 0.95, as it
  # divides by 14 where the step is 15 F wide.
  def defrost_derate_factor(oat_f)
    if oat_f > 47
      1
    elsif oat_f > 35
      ((0.03 / 12) * (oat_f - 35)) + 0.95
    elsif oat_f > 20
      ((0.05 / 14) * (oat_f - 20)) + 0.90
    elsif oat_f > 5
      ((0.05 / 15) * (oat_f - 5)) + 0.85
    else
      [((0.05 / 5) * oat_f) + 0.8, 0.8].max
    end
  end

  # The curves of a heat pump, as they are in its entry of the spec.
  def heat_pump_curves
    temperatures = { type: 'Biquadratic', min_x: -40.0, max_x: 100.0, min_y: -40.0, max_y: 100.0, min_out: 0.05, max_out: 10.0 }
    {
      cap_ft: temperatures.merge(name: 'HPWH-Cap-fT', coefficients: HEAT_PUMP_CAPACITY),
      eir_ft: temperatures.merge(name: 'HPWH-EIR-fT', coefficients: HEAT_PUMP_INPUT_RATIO),
      eir_fplr: { type: 'Quadratic', name: 'HPWH-EIR-PLR', coefficients: HEAT_PUMP_PART_LOAD }
    }
  end

  # A name no object of the model has: the one asked for, or that with the first number that makes it one.
  #
  # @param taken [Set<String>] the names in use, in lower case. The new name is added
  # @param separator [String] goes before the number. A name of an EnergyManagementSystem object has no spaces
  # @return [String] the name
  def free_name(taken, name, separator = ' ')
    base = name.sub(/#{separator}\d+\z/, '')
    free = name
    number = 0
    free = "#{base}#{separator}#{number += 1}" while taken.include?(free.downcase)
    taken << free.downcase
    free
  end

  # The construction of the pipe of a heat pump loop that loses heat to the room it is in: 3/4 in type L copper, with 1/2 in of insulation.
  # The HVAC spec refers to a construction by its name, so this is made in the model.
  #
  # @return [OpenStudio::Model::Construction] the construction
  def add_pipe_construction(model)
    # Material for 3/4in type L (heavy duty) copper pipe
    copper_pipe = OpenStudio::Model::StandardOpaqueMaterial.new(model)
    copper_pipe.setName('Copper pipe 0.75in type L')
    copper_pipe.setRoughness('Smooth')
    copper_pipe.setThickness(OpenStudio.convert(0.045, 'in', 'm').get)
    copper_pipe.setThermalConductivity(386.0)
    copper_pipe.setDensity(OpenStudio.convert(556, 'lb/ft^3', 'kg/m^3').get)
    copper_pipe.setSpecificHeat(OpenStudio.convert(0.092, 'Btu/lb*R', 'J/kg*K').get)
    copper_pipe.setThermalAbsorptance(0.9) # @todo find reference for property
    copper_pipe.setSolarAbsorptance(0.7) # @todo find reference for property
    copper_pipe.setVisibleAbsorptance(0.7) # @todo find reference for property

    # pipe_insulation_thickness = 0.0127, # 1/2in
    pipe_insulation_thickness_in = OpenStudio.convert(0.0127, 'm', 'in').get
    insulation = OpenStudio::Model::StandardOpaqueMaterial.new(model)
    insulation.setName("Fiberglass batt #{pipe_insulation_thickness_in.round(2)}in")
    insulation.setRoughness('Smooth')
    insulation.setThickness(OpenStudio.convert(pipe_insulation_thickness_in, 'in', 'm').get)
    insulation.setThermalConductivity(OpenStudio.convert(0.46, 'Btu*in/hr*ft^2*R', 'W/m*K').get)
    insulation.setDensity(OpenStudio.convert(0.7, 'lb/ft^3', 'kg/m^3').get)
    insulation.setSpecificHeat(OpenStudio.convert(0.2, 'Btu/lb*R', 'J/kg*K').get)
    pipe_construction = OpenStudio::Model::Construction.new(model)
    pipe_construction.setName("Copper pipe 0.75in type L with #{pipe_insulation_thickness_in.round(2)}in fiberglass batt")
    pipe_construction.setLayers([insulation, copper_pipe])
    pipe_construction
  end

  # The HVAC creator spec of the upgrade: for each boiler a loop with air source heat pumps, and a heat exchanger in front of the
  # boiler through which that loop heats the hot water. An EnergyManagementSystem program turns a loop off in the cold. See
  # OpenstudioStandards::HVAC.apply_hvac, and docs/HVACCreator.md of comstock-typical, for what a spec can hold.
  #
  # TODO: every boiler gets a loop with heat pumps of its own.
  #
  # @param model [OpenStudio::Model::Model] the model, which this only reads
  # @param upgrades [Array<Hash>] the boilers, each with the units and the capacity_w of its heat pumps
  # @param setpoint_managers [Array<OpenStudio::Model::SetpointManagerScheduled>] those of the hot water loop
  # @param resized_loops [Array<OpenStudio::Model::PlantLoop>] the loops that get the setpoint as their design temperature
  # @param pipe_construction [String] name of the construction of a pipe that loses heat
  # @return [Hash] the spec
  def upgrade_spec(model, upgrades, setpoint_managers, resized_loops, hw_setpoint_c, options, pipe_construction)
    taken = model.objects.map { |object| object.nameString.downcase }.to_set
    hot_water_loop = upgrades.first[:boiler].plantLoop.get
    setpoint, pipe_air, pipe_velocity = ['Heat Pump Heating Temperature Setpoint', 'HP Pipe Ambient Schedule', 'HP Piping Air Velocity Schedule'].map { |name| free_name(taken, name) }
    sensor, calling_manager = ['OATVestibule', 'Programs_At_Beginning_Of_Timestep'].map { |name| free_name(taken, name, '_') }
    schedules = [{ name: setpoint, value_c: hw_setpoint_c }, { name: pipe_air, value_c: 21.1111 }, { name: pipe_velocity, value: 0.3 }]

    # updating the setpoint managers to match the heat pump setpoint schedule
    # TODO: one that sets the highest or the lowest temperature of the water gets the setpoint as well
    changed_loops = [hot_water_loop, *resized_loops].uniq(&:handle).map do |plant_loop|
      entry = { existing: true, name: plant_loop.nameString }
      entry[:design_info] = { supply_temp_c: hw_setpoint_c } if resized_loops.map(&:handle).include?(plant_loop.handle)
      entry[:controls] = setpoint_managers.map { |manager| { spm_type: 'Scheduled', name: manager.nameString, spm_sch_name: setpoint, ctrl_var: manager.controlVariable } } if plant_loop.handle == hot_water_loop.handle && !setpoint_managers.empty?
      entry
    end

    parts = upgrades.map do |upgrade|
      loop_name = free_name(taken, 'Heat Pump Loop')
      loop_setpoint, availability = ['HP Loop Supply Temp Schedule', "#{loop_name} Availability Schedule"].map { |name| free_name(taken, name) }
      actuator, program = ["#{loop_name.tr(' ', '_')}_Availability", 'Availability_Schedule_Program_by_Line'].map { |name| free_name(taken, name, '_') }
      bypass = ->(side) { { obj_type: 'PipeAdiabatic', name: free_name(taken, "#{loop_name} #{side} Bypass") } }
      heat_pumps = Array.new(upgrade[:units]) do |index|
        { obj_type: 'HeatPumpPlantLoopEIRHeating', name: free_name(taken, "HeatPump #{index + 1}"), condenser_type: 'AirSource', capacity_w: upgrade[:capacity_w], cop: options[:cop], **heat_pump_curves }
      end
      {
        schedules: [{ name: loop_setpoint, value_c: hw_setpoint_c, constant_object: true }, { name: availability, value: 1.0, constant_object: true }],
        plant_loop: {
          name: loop_name,
          role: 'intermediate',
          design_info: { loop_type: 'Heating', supply_temp_c: hw_setpoint_c },
          max_loop_temp_c: 100.0,
          min_loop_temp_c: 10.0,
          load_distribution_scheme: 'SequentialLoad',
          availability: { schedule_name: availability },
          controls: [{ spm_type: 'Scheduled', name: free_name(taken, 'HP Loop Supply Temp Setpoint Manager'), spm_sch_name: loop_setpoint }],
          # 15 ft for primary pump for a priamry-secondary system based on Appendix G
          supply_inlet_components: [{ obj_type: 'PumpConstantSpeed', name: free_name(taken, 'Heat pump circulation Pump'), pump_head_pa: 44834.7 }],
          # the pipes are given one by one: the usual ones of the creator are more, and each pipe that EnergyPlus works through
          # changes the results a little
          loop_pipes: false,
          supply_branches: [bypass.call('Supply Equipment'), *heat_pumps].map { |component| [component] },
          demand_components: [bypass.call('Coil')],
          # heat loss pipe to avoid heat build up from pump operation due to adiabatic piping assumptions
          # TODO: it has the length and the diameter OpenStudio gives a pipe (100 m, 5 cm), whatever the size of the building
          demand_inlet_components: [{ obj_type: 'PipeIndoor', name: free_name(taken, "#{loop_name} Demand Inlet Pipe"), construction_name: pipe_construction, air_temp_sch_name: pipe_air, air_velocity_sch_name: pipe_velocity }]
        },
        heat_exchanger: {
          operation: 'add_to',
          select: { what: 'plant_loop', name: hot_water_loop.nameString },
          before: { name: upgrade[:boiler].nameString },
          supply_components: [{ obj_type: 'HeatExchangerFluidToFluid', name: free_name(taken, 'HX for heat pump'), plant_loop_name: loop_name, hx_mode_type: 'Ideal', control_type: 'UncontrolledOn', hx_end_use: 'LoopToLoop' }]
        },
        actuator: { name: actuator, component_name: availability, component_type: 'Schedule:Constant', control_type: 'Schedule Value' },
        # EMS code to turn of the heat pump if outdoor air temp is lower than the cut off temperature
        program: { name: program, body: "IF #{sensor} > #{options[:cutoff_c]}\nSET #{actuator} = 1\nELSE\nSET #{actuator} = 0\nENDIF" }
      }
    end

    # replace the ng boilers by electric resistance boilers if the user wants no gas as the backup
    # TODO: they keep the efficiency curve and the name of the gas boiler
    backup = { operation: 'change', select: { what: 'component', type: 'BoilerHotWater', name: upgrades.map { |upgrade| upgrade[:boiler].nameString } }, set: { obj_type: 'BoilerHotWater', fuel_type: 'Electricity', eff: 1.0 } }

    {
      schedules: schedules + parts.flat_map { |part| part[:schedules] },
      plant_loop_info: changed_loops + parts.map { |part| part[:plant_loop] },
      retrofit_info: parts.map { |part| part[:heat_exchanger] } + (options[:electric_backup] ? [backup] : []),
      ems_info: [{
        sensors: [{ name: sensor, variable: 'Site Outdoor Air Drybulb Temperature', keyname: 'Environment' }],
        actuators: parts.map { |part| part[:actuator] },
        programs: parts.map { |part| part[:program] },
        calling_managers: [{ name: calling_manager, calling_point: 'BeginZoneTimestepAfterInitHeatBalance', program_names: parts.map { |part| part[:program][:name] } }]
      }]
    }
  end

  # Autosize what the hot water temperature decides, which can have a size for the old one: pumps, coils, and the water flows of the
  # units and terminals the coils are in.
  #
  # The HVAC spec can autosize a hot water loop as a whole (autosize_flows). That is not used: it autosizes the flow of the loop as
  # well, and leaves the pumps of other loops, so the buildings would not be those this measure made before.
  def autosize_heating(model, hw_setpoint_c)
    model.getPlantLoops.each do |plant_loop|
      # TODO: this autosizes the pumps of all loops, those of chilled, condenser and service water too, and no headered pumps
      plant_loop.supplyComponents.each do |component|
        pump = [component.to_PumpVariableSpeed, component.to_PumpConstantSpeed].find(&:is_initialized)
        next if pump.nil?

        pump.get.autosizeRatedFlowRate
        pump.get.autosizeRatedPowerConsumption
      end

      # autosizing coil properties and adjusting rated inlete water temperature to match the HP boiler setpoint
      plant_loop.demandComponents.each do |component|
        if component.to_CoilHeatingWater.is_initialized
          coil = component.to_CoilHeatingWater.get
          coil.autosizeUFactorTimesAreaValue
          coil.autosizeMaximumWaterFlowRate
          coil.autosizeRatedCapacity
          coil.setRatedInletWaterTemperature(hw_setpoint_c)
          coil.setRatedOutletWaterTemperature(hw_setpoint_c - plant_loop.sizingPlant.loopDesignTemperatureDifference.to_f)
        elsif component.to_CoilHeatingWaterBaseboard.is_initialized
          coil = component.to_CoilHeatingWaterBaseboard.get
          coil.autosizeUFactorTimesAreaValue
          coil.autosizeMaximumWaterFlowRate
          coil.autosizeHeatingDesignCapacity
        end
      end
    end

    model.getSizingSystems.each(&:autosizeHeatingDesignCapacity)

    # autosizing the Maximum Hot Water/steam Flow Rate.
    model.getAirTerminalSingleDuctVAVReheats.each(&:autosizeMaximumHotWaterOrSteamFlowRate)
    # other terminals and zone equipment keep the flow hard-sized at the old setpoint; EnergyPlus sizes their coils to
    # it and fails at 140F when loads drop (Package_3 fan coils: 'Autosizing of heating coil UA failed')
    hw_coil = ->(coil) { coil.to_CoilHeatingWater.is_initialized }
    (model.getZoneHVACFourPipeFanCoils + model.getZoneHVACUnitHeaters + model.getAirTerminalSingleDuctConstantVolumeFourPipeInductions).each do |e|
      e.autosizeMaximumHotWaterFlowRate if hw_coil.call(e.heatingCoil)
    end
    (model.getAirTerminalSingleDuctConstantVolumeReheats + model.getAirTerminalSingleDuctParallelPIUReheats +
     model.getAirTerminalSingleDuctSeriesPIUReheats + model.getAirTerminalSingleDuctVAVHeatAndCoolReheats).each do |t|
      t.autosizeMaximumHotWaterorSteamFlowRate if hw_coil.call(t.reheatCoil)
    end
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # use the built-in error checking
    unless runner.validateUserArguments(arguments(model), user_arguments)
      return false
    end

    # report initial condition of model
    hpwh_ic = model.getBoilerHotWaters.size
    runner.registerInitialCondition("The building started with #{hpwh_ic} hot water boilers.")

    # assign the user inputs to variables
    keep_setpoint = runner.getBoolArgumentValue('keep_setpoint', user_arguments)
    hw_setpoint_f = runner.getDoubleArgumentValue('hw_setpoint_F', user_arguments)
    autosize_hc = runner.getBoolArgumentValue('autosize_hc', user_arguments)

    sizing_method = runner.getStringArgumentValue('sizing_method', user_arguments)
    hp_sizing_temp_f = runner.getDoubleArgumentValue('hp_sizing_temp', user_arguments)
    hp_sizing_per_100 = runner.getDoubleArgumentValue('hp_sizing_per', user_arguments)

    hp_sizing_temp = OpenStudio.convert(hp_sizing_temp_f, 'F', 'C').get

    hp_des_cap = runner.getDoubleArgumentValue('hp_des_cap', user_arguments)
    cop = runner.getDoubleArgumentValue('cop', user_arguments)
    hpwh_cutoff_t_f = runner.getDoubleArgumentValue('hpwh_cutoff_T', user_arguments)
    hpwh_design_oat_f = runner.getDoubleArgumentValue('hpwh_Design_OAT', user_arguments)

    # Unit conversion
    hpwh_cutoff_t = OpenStudio.convert(hpwh_cutoff_t_f, 'F', 'C').get

    bu_type = runner.getStringArgumentValue('bu_type', user_arguments)

    # check for existence of water heater boiler (if "all" is selected)
    if model.getBoilerHotWaters.empty?
      runner.registerAsNotApplicable('No hot water boiler found in the model. Measure not applicable.')
      return true
    end

    if hw_setpoint_f > 160
      runner.registerWarning("#{hw_setpoint_f}F is above or near the limit of the HP performance curves. If the simulation fails with cooling capacity less than 0, you have exceeded performance limits. Consider setting max temp to less than 160F.")
    end

    # Find all ng boilers in the hot water loop
    whtrs = gas_boilers(model)

    # don't apply this measure if no ng boiler exist in the hot water loop
    if whtrs.empty?
      runner.registerAsNotApplicable('No natural gas hot water boiler found in the Hot Water Loop. Measure not applicable.')
      return true
    end

    hot_water_loop = whtrs.first.plantLoop.get
    setpoint_managers = scheduled_setpoint_managers(runner, hot_water_loop)
    return false if setpoint_managers.nil?

    # keep the origional hot water setpoint, or assign a new one based on user input
    hw_setpoint_c = keep_setpoint ? existing_setpoint_c(runner, hot_water_loop, setpoint_managers) : OpenStudio.convert(hw_setpoint_f, 'F', 'C').get
    return false if hw_setpoint_c.nil?

    # changing hardsized heating coil values by autosizing, only for a new setpoint and if user choose to
    # TODO: with a new setpoint and autosize_hc false the design temperature of the hot water loop stays that of the old setpoint
    resize = !keep_setpoint && autosize_hc
    resized_loops = resize ? hot_water_loops(model) : []
    if resize
      # a coil is rated with the temperature difference of its loop
      other_coils = model.getCoilHeatingWaters.select { |coil| coil.plantLoop.is_initialized && !resized_loops.map(&:handle).include?(coil.plantLoop.get.handle) }
      unless other_coils.empty?
        runner.registerError("#{other_coils.map(&:nameString).join(', ')}: on a loop that is not a Hot Water Loop, cannot size the heating coils for the new setpoint.")
        return false
      end
    end

    # estimating total ng boilers heating capacity in the hot water loop
    tot_blr_cap = whtrs.sum do |whtr|
      capacity = [whtr.nominalCapacity, whtr.autosizedNominalCapacity].find(&:is_initialized)
      capacity.nil? ? 0 : capacity.get.to_f
    end

    #### unitary systems consideration #####
    # if the model has unitary systems that are autosized without specifying the flow rate method during heating operation, running the 'autosizing' measure will crush with
    # the following error "Blank field not allowed for this coil type when cooling coil air flow rate is not AutoSized". To avoid this, if the flow rate method is blank, a default method
    # called "SupplyAirFlowRate" is assigned

    unitarys = model.getAirLoopHVACUnitarySystems
    unitarys.each do |unit|
      flowmethod = unit.supplyAirFlowRateMethodDuringHeatingOperation
      runner.registerInfo("flow method is #{flowmethod} ")
      if model.version < OpenStudio::VersionString.new('3.7.0')
        if flowmethod == ''
          unit.setSupplyAirFlowRateMethodDuringHeatingOperation('SupplyAirFlowRate')
          runner.registerInfo("SupplyAirFlowRateMethodDuringHeatingOperation is reset to use 'SupplyAirFlowRate' method")
        end
      else
        if flowmethod == ''
          unit.autosizeSupplyAirFlowRateDuringHeatingOperation
          runner.registerInfo("SupplyAirFlowRateMethodDuringHeatingOperation is reset to use 'SupplyAirFlowRate' method")
        end
      end
    end

    # perform autosizing to find boiler capacity if hard coded values don't exist in the model
    if tot_blr_cap == 0
      # Make the standard applier
      standard = Standard.build('ComStock DOE Ref Pre-1980')

      # Run a sizing run to determine equipment capacities and flow rates
      if standard.model_run_sizing_run(model, "#{Dir.pwd}/hardsize_model_SR") == false
        runner.registerError('Sizing run for Hardsize model failed, cannot hard-size model.')
        puts('Sizing run for Hardsize model failed, cannot hard-size model.')
        return false
      end

      # Hard sizing every object in the model.
      model.applySizingValues
    end

    ##### adding of heat pumps #########
    # what each boiler gets, worked out for all of them before anything is changed
    options = { sizing_method: sizing_method, hp_sizing_per: hp_sizing_per_100, hp_sizing_temp_c: hp_sizing_temp, cutoff_c: hpwh_cutoff_t, design_oat_f: hpwh_design_oat_f, cop: cop, electric_backup: bu_type.include?('New Electric Resistance Heater') }
    unit_w = hp_des_cap * 1000
    upgrades = []
    whtrs.each do |whtr|
      heat_pumps = heat_pumps_for(runner, model, whtr, hw_setpoint_c, options, unit_w)
      return false if heat_pumps.nil?

      # TODO: when one heat pump is enough for a boiler, its capacity takes the place of hp_des_cap for the boilers after it
      unit_w = heat_pumps[:capacity_w]
      upgrades << heat_pumps.merge(boiler: whtr)
    end

    pipe_construction = add_pipe_construction(model)
    spec = upgrade_spec(model, upgrades, setpoint_managers, resized_loops, hw_setpoint_c, options, pipe_construction.nameString)
    begin
      OpenstudioStandards::HVAC.apply_hvac(model, spec, strict: true, trial: false)
    rescue ArgumentError => e
      runner.registerError("Could not add the heat pumps: #{e.message}")
      return false
    end

    whtrs.each do |whtr|
      runner.registerInfo(options[:electric_backup] ? "#{whtr.name} ng boiler was replaced by electric resisance water heater" : "#{whtr.name} ng boiler is used as backup water heater")
      runner.registerInfo('Heat Pump Loop added.')
    end

    # report when the heat pumps can run
    spec[:ems_info].first[:actuators].each { |actuator| OpenStudio::Model::OutputVariable.new('Schedule Value', model).setKeyValue(actuator[:component_name]) }

    autosize_heating(model, hw_setpoint_c) if resize

    # Register final condition
    whs_ic = model.getBoilerHotWaters.size
    hp_ic =  model.getHeatPumpPlantLoopEIRHeatings.size

    runner.registerFinalCondition("The building finished with #{whs_ic} hot water boilers and #{hp_ic} heat pump water heater(s).")
    true
  end
end

# register the measure to be used by the application
ReplaceBoilerWithHeatPump.new.registerWithApplication
