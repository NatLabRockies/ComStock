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

# start the measure
class CondensingBoilers < OpenStudio::Measure::ModelMeasure
  require 'comstock-typical'

  # human readable name
  def name
    # Measure name should be the title case of the class name.
    'condensing_boilers'
  end

  # human readable description
  def description
    'This measure replaces an exising natural gas boiler with a condensing gas boiler.'
  end

  # human readable description of modeling approach
  def modeler_description
    'This measure replaces an exising natural gas boiler with a condensing gas boiler. The measure loops through existing boiler objects and increases the efficiency, lowers the water supply temperature, and modifies the performance curve to represent condensing boilers.'
  end

  ## USER ARGS ---------------------------------------------------------------------------------------------------------
  # define the arguments that the user will input
  def arguments(_model)
    OpenStudio::Measure::OSArgumentVector.new
  end
  ## END USER ARGS -----------------------------------------------------------------------------------------------------

  # Whether a boiler is a supplemental boiler located on a condenser loop, whose loop temperatures stay as they are
  #
  # @param boiler [OpenStudio::Model::BoilerHotWater] the boiler
  # @return [Boolean]
  def supplemental?(boiler)
    # TODO: goes by the name only, so a supplemental boiler of any other name has its condenser loop changed like a hot water loop
    boiler.name.get.include?('Supplemental')
  end

  # The HVAC creator spec of the upgrade: what the measure changes of the boilers, their loops and the hot water coils.
  # See OpenstudioStandards::HVAC.apply_hvac, and docs/HVACCreator.md of comstock-typical, for what it can hold.
  #
  # @param model [OpenStudio::Model::Model] the model, which this only reads
  # @return [Hash] the spec
  def upgrade_spec(model)
    # design supply temperature of 180F, with a delta T of 22.2 C for a return temperature of 140F
    hw_setpoint_c = OpenStudio.convert(180, 'F', 'C').get
    hw_delta_t_c = 22.2

    # the loops of all but the supplemental boilers get the new design temperatures, and an outdoor air reset in place of
    # their setpoint managers: hw temp 140F for air temp >50F, hw temp 180F for air temp <20F
    # TODO: hard sized flows of the loops, pumps, boilers and coils stay as they are, though the design temperature difference changes
    loops = model.getBoilerHotWaters.reject { |boiler| supplemental?(boiler) }.map { |boiler| boiler.plantLoop.get }.uniq(&:handle)
    loop_entries = loops.map do |plant_loop|
      { name: plant_loop.name.to_s, existing: true,
        design_info: { supply_temp_c: hw_setpoint_c, temp_delta_k: hw_delta_t_c },
        controls: [{ spm_type: 'OutdoorAirReset', setpoint_at_oat_low_f: 180.0, oat_low_f: 20.0, setpoint_at_oat_high_f: 140.0, oat_high_f: 50.0 }] }
    end

    # TODO: this is every boiler, so an electric boiler of 100% efficiency gets the 95% and the curve of a condensing gas boiler too
    boilers = {
      operation: 'change', select: { what: 'component', type: 'BoilerHotWater' },
      set: {
        obj_type: 'BoilerHotWater', eff: 0.95, outlet_temp_limit_c: hw_setpoint_c, eff_curve_temp_eval_var: 'EnteringBoiler',
        eff_curve: { type: 'Biquadratic', name: 'Condensing Boiler Biquadratic Curve',
                     coefficients: [1.144514, -0.02399, -0.01156, -0.00439, 0.000019, 0.000393],
                     min_x: 0.05, max_x: 1.0, max_out: 1.032,
                     min_y: OpenStudio.convert(90, 'F', 'C').get, max_y: OpenStudio.convert(160, 'F', 'C').get }
      }
    }

    # TODO: this is every hot water coil, so those on loops whose temperatures the measure does not change get new rated temperatures too
    coils = {
      operation: 'change', optional: true, select: { what: 'component', type: 'CoilHeatingWater' },
      set: { obj_type: 'CoilHeatingWater', ewt_c: hw_setpoint_c, lwt_c: hw_setpoint_c - hw_delta_t_c }
    }

    { plant_loop_info: loop_entries, retrofit_info: [boilers, coils] }
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # report initial condition of model
    num_boilers = model.getBoilerHotWaters.size
    runner.registerInitialCondition("The building started with #{num_boilers} hot water boilers.")

    # check for existence of water heater boiler
    if model.getBoilerHotWaters.empty?
      runner.registerAsNotApplicable('No hot water boilers found in the model. Measure not applicable ')
      return true
    end

    boilers = model.getBoilerHotWaters
    loose = boilers.find { |boiler| !supplemental?(boiler) && boiler.plantLoop.empty? }
    unless loose.nil?
      runner.registerError("Boiler #{loose.name} is not on a plant loop, so the hot water temperatures cannot be changed.")
      return false
    end

    names = boilers.map { |boiler| "#{supplemental?(boiler) ? 'Supplemental' : 'Main'} Condensing Boiler Thermal Eff 0.95" }
    boilers.each do |boiler|
      runner.registerInfo("Existing boiler #{boiler.name} has nominal efficiency #{boiler.nominalThermalEfficiency}, fuel type #{boiler.fuelType}, and nominal capacity #{boiler.nominalCapacity} W.")
      next if supplemental?(boiler)

      # TODO: the setpoints are 180F for ≤20F and 140F for ≥50F
      runner.registerInfo('Added outdoor air reset setpoint manager to hot water loop with 140F for ≤20F and 120F for ≥50F.')
    end

    begin
      # strict, so that a part of the spec that would have no effect is an error too. No trial build in a copy of the model: a measure
      # that fails stops the workflow, so the model need not be kept as it was
      OpenstudioStandards::HVAC.apply_hvac(model, upgrade_spec(model), strict: true, trial: false)
    rescue ArgumentError => e
      runner.registerError("Could not upgrade the boilers: #{e.message}")
      return false
    end

    # rename the boilers. Those of a kind all get the same name, which OpenStudio numbers
    boilers.zip(names) { |boiler, name| boiler.setName(name) }

    # Register final condition
    runner.registerFinalCondition("The building finished with #{num_boilers} condensing boilers.")
    true
  end
end

# register the measure to be used by the application
CondensingBoilers.new.registerWithApplication
