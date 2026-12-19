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

require 'openstudio'
require 'openstudio/measure/ShowRunnerOutput'
require 'minitest/autorun'
require_relative '../measure'
require 'fileutils'
require_relative '../../../../test/helpers/minitest_helper'
# Tests for the ReplaceBoilerWithHeatPump measure.
class ReplaceBoilerWithHeatPumpTest < Minitest::Test
  # Boiler capacity applied to the test model so the measure skips its sizing run,
  # which would need a weather file and an EnergyPlus run.
  BOILER_CAPACITY_W = 100_000.0

  def model_path
    "#{File.dirname(__FILE__)}/SmallHotel-2A.osm"
  end

  def load_model(boiler_capacity_w: BOILER_CAPACITY_W)
    translator = OpenStudio::OSVersion::VersionTranslator.new
    model = translator.loadModel(model_path)
    refute(model.empty?)
    model = model.get
    model.getBoilerHotWaters.each { |boiler| boiler.setNominalCapacity(boiler_capacity_w) }
    model
  end

  def run_measure(model, args_hash = {})
    measure = ReplaceBoilerWithHeatPump.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)

    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    arguments.each do |arg|
      temp_arg_var = arg.clone
      assert(temp_arg_var.setValue(args_hash[arg.name])) if args_hash.key?(arg.name)
      argument_map[arg.name] = temp_arg_var
    end

    measure.run(model, runner, argument_map)
    result = runner.result
    show_output(result)
    result
  end

  # The measure adds as many heat pumps as needed to meet the target capacity,
  # each no larger than hp_des_cap (40 kW by default), on a new 'Heat Pump Loop'.
  def assert_heat_pumps_added(model, hp_des_cap_kw: 40.0)
    heat_pumps = model.getHeatPumpPlantLoopEIRHeatings
    refute_empty(heat_pumps)
    heat_pumps.each do |hp|
      assert_operator(hp.referenceCapacity.get, :<=, (hp_des_cap_kw * 1000) + 1e-6)
    end
    assert(model.getPlantLoopByName('Heat Pump Loop').is_initialized)
  end

  def save_model(model, name)
    output_dir = "#{File.dirname(__FILE__)}/output"
    FileUtils.mkdir_p(output_dir)
    model.save("#{output_dir}/#{name}.osm", true)
  end

  def test_good_argument_values
    model = load_model
    result = run_measure(model)

    assert_equal('Success', result.value.valueName)
    assert_heat_pumps_added(model)
    # the existing gas boiler is kept as backup by default
    assert_equal(1, model.getBoilerHotWaters.size)
    assert_equal('NaturalGas', model.getBoilerHotWaters.first.fuelType)
    save_model(model, 'test_good_argument_values')
  end

  def test_empty_model
    model = OpenStudio::Model::Model.new
    result = run_measure(model)

    assert_equal('NA', result.value.valueName)
    assert_empty(model.getHeatPumpPlantLoopEIRHeatings)
  end

  def test_no_gas_boiler
    model = load_model
    model.getBoilerHotWaters.each { |boiler| boiler.setFuelType('Electricity') }
    result = run_measure(model)

    assert_equal('NA', result.value.valueName)
    assert_empty(model.getHeatPumpPlantLoopEIRHeatings)
  end

  def test_percentage_of_peak_load_with_electric_backup
    model = load_model
    result = run_measure(model, {
                           'sizing_method' => 'Percentage of Peak Load',
                           'hp_sizing_per' => 50.0,
                           'bu_type' => 'New Electric Resistance Heater'
                         })

    assert_equal('Success', result.value.valueName)
    assert_heat_pumps_added(model)
    boiler = model.getBoilerHotWaters.first
    assert_equal('Electricity', boiler.fuelType)
    assert_in_delta(1.0, boiler.nominalThermalEfficiency, 1e-6)
    save_model(model, 'test_percentage_of_peak_load_with_electric_backup')
  end

  def test_keep_setpoint
    model = load_model
    hw_loop = model.getPlantLoopByName('Hot Water Loop').get
    spm = hw_loop.supplyOutletNode.setpointManagers.first.to_SetpointManagerScheduled.get
    original_setpoint_c = spm.schedule.to_ScheduleRuleset.get.defaultDaySchedule.values.first

    result = run_measure(model, { 'keep_setpoint' => true })

    assert_equal('Success', result.value.valueName)
    new_schedule = model.getScheduleRulesetByName('Heat Pump Heating Temperature Setpoint').get
    assert_in_delta(original_setpoint_c, new_schedule.defaultDaySchedule.values.first, 1e-6)
  end
end
