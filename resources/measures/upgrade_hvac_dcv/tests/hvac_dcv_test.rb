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
require 'openstudio'
require 'openstudio/measure/ShowRunnerOutput'
require 'fileutils'
require 'minitest/autorun'
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'


class HVACDCVTest < Minitest::Test
  # all tests are a sub definition of this class, e.g.:
  # def test_new_kind_of_test
  #   # test content
  # end

  def test_number_of_arguments_and_argument_names
    # this test ensures that the current test is matched to the measure inputs
    test_name = 'test_number_of_arguments_and_argument_names'
    puts "\n######\nTEST:#{test_name}\n######\n"

    # create an instance of the measure
    measure = HVACDCV.new

    # make an empty model
    model = OpenStudio::Model::Model.new

    # get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(0, arguments.size)
  end

  # return file paths to test models in test directory
  def models_for_tests
    paths = Dir.glob(File.join(File.dirname(__FILE__), '../../../tests/models/*.osm'))
    paths = paths.map { |path| File.expand_path(path) }
    return paths
  end

  # return file paths to epw files in test directory
  def epws_for_tests
    paths = Dir.glob(File.join(File.dirname(__FILE__), '../../../tests/weather/*.epw'))
    paths = paths.map { |path| File.expand_path(path) }
    return paths
  end

  def load_model(osm_path)
    translator = OpenStudio::OSVersion::VersionTranslator.new
    model = translator.loadModel(OpenStudio::Path.new(osm_path))
    assert(!model.empty?)
    model = model.get
    return model
  end

  def run_dir(test_name)
    # always generate test output in specially named 'output' directory so result files are not made part of the measure
    path = "#{File.dirname(__FILE__)}/output/#{test_name}"
    unless File.directory?(path)
      FileUtils.mkdir_p(path)
    end
    return path
  end

  def model_output_path(test_name)
    return "#{run_dir(test_name)}/#{test_name}.osm"
  end

  def sql_path(test_name)
    return "#{run_dir(test_name)}/run/eplusout.sql"
  end

  def report_path(test_name)
    return "#{run_dir(test_name)}/reports/eplustbl.html"
  end

  # applies the measure and then runs the model
  def apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false)
    assert(File.exist?(osm_path))
    assert(File.exist?(epw_path))

    # create run directory if it does not exist
    FileUtils.mkdir_p(run_dir(test_name))
    assert(File.exist?(run_dir(test_name)))

    # change into run directory for tests
    start_dir = Dir.pwd
    Dir.chdir run_dir(test_name)

    # remove prior runs if they exist
    FileUtils.rm_f(model_output_path(test_name))
    FileUtils.rm_f(report_path(test_name))

    # copy the osm and epw to the test directory
    # new_osm_path = File.expand_path("#{Dir.pwd}/#{File.basename(osm_path)}")
    new_osm_path = "#{Dir.pwd}/#{File.basename(osm_path)}"
    FileUtils.cp(osm_path, new_osm_path)
    new_epw_path = "#{Dir.pwd}/#{File.basename(epw_path)}"
    FileUtils.cp(epw_path, new_epw_path)
    # create an instance of a runner
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)

    # load the test model
    model = load_model(new_osm_path)

    controllers_with_dcv_disabled = []
    model.getAirLoopHVACs.each do |air_loop_hvac|
      next unless air_loop_hvac.airLoopHVACOutdoorAirSystem.is_initialized

      controller_mv = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.controllerMechanicalVentilation
      next if controller_mv.demandControlledVentilation

      controller_mv.setAvailabilitySchedule(model.alwaysOffDiscreteSchedule)
      controllers_with_dcv_disabled << controller_mv
    end

    # set model weather file
    epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(new_epw_path))
    OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
    assert(model.weatherFile.is_initialized)

    # run the measure
    puts "\nAPPLYING MEASURE..."
    measure.run(model, runner, argument_map)
    result = runner.result
    result_success = result.value.valueName == 'Success'

    controllers_with_dcv_disabled.each do |controller_mv|
      next unless controller_mv.demandControlledVentilation

      assert_equal(model.alwaysOnDiscreteSchedule, controller_mv.availabilitySchedule)
    end

    # show the output
    show_output(result)

    # save model
    model.save(model_output_path(test_name), true)

    if run_model && result_success
      puts "\nRUNNING MODEL..."

      std = Standard.build('ComStock DEER 2020')
      std.model_run_simulation_and_log_errors(model, run_dir(test_name))

      # check that the model ran successfully
      assert(File.exist?(sql_path(test_name)))
    end

    # change back directory
    Dir.chdir(start_dir)

    return result
  end

  # create an array of hashes with model name, weather, and expected result
  def models_to_test
    test_sets = []
    test_sets << { model: 'LargeOffice_VAV_chiller_boiler', weather: 'VA_MANASSAS_724036_12', result: 'Success' }
    test_sets << { model: 'Stripmall_Pre1980_8A', weather: 'GA_ROBINS_AFB_722175_12', result: 'Success' }
    test_sets << { model: 'Stripmall_Pre1980_8A_new_OA', weather: 'GA_ROBINS_AFB_722175_12', result: 'Success' }
    test_sets << { model: 'Baseboard_electric_heat_3B', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'Quick_Service_Restaurant_Pre1980_3A', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'Quick_Service_Restaurant_CA', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'Residential_heat_pump_3B', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'DOAS_wshp_gshp_3A', weather: 'GA_ROBINS_AFB_722175_12', result: 'NA' }
    test_sets << { model: 'Outpatient_VAV_chiller_PFP_boxes', weather: 'GA_ROBINS_AFB_722175_12', result: 'Success' }
    test_sets << { model: 'Retail_DEERPre1975_CEC16', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'Success' }
    test_sets << { model: 'Full_Service_Restaurant_4A', weather: 'GA_ROBINS_AFB_722175_12', result: 'NA' }
    test_sets << { model: 'Full_Service_Restaurant_CA', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'Small_Hotel_CA', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'Large_Hotel_CA', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    return test_sets
  end

  def test_models
    test_name = 'test_models'
    puts "\n######\nTEST:#{test_name}\n######\n"

    models_to_test.each do |set|
      instance_test_name = set[:model]
      puts "instance test name: #{instance_test_name}"
      osm_path = models_for_tests.select { |x| set[:model] == File.basename(x, '.osm') }
      epw_path = epws_for_tests.select { |x| set[:weather] == File.basename(x, '.epw') }
      assert(!osm_path.empty?)
      assert(!epw_path.empty?)
      osm_path = osm_path[0]
      epw_path = epw_path[0]

      # create an instance of the measure
      measure = HVACDCV.new

      # load the model; only used here for populating arguments
      model = load_model(osm_path)

      # set arguments here; will vary by measure
      arguments = measure.arguments(model)
      argument_map = OpenStudio::Measure::OSArgumentMap.new

      # apply the measure to the model and optionally run the model
      result = apply_measure_and_run(instance_test_name, measure, argument_map, osm_path, epw_path, run_model: false)

      # check the measure result; result values will equal Success, Fail, or Not Applicable
      # also check the amount of warnings, info, and error messages
      # use if or case statements to change expected assertion depending on model characteristics
      assert_equal(set[:result].to_s, result.value.valueName.to_s)
    end
  end

  # supporting method: the design specification outdoor air objects of the spaces of an air loop
  def outdoor_air_objects(air_loop_hvac)
    air_loop_hvac.thermalZones.flat_map(&:spaces).map(&:designSpecificationOutdoorAir).select(&:is_initialized).map(&:get)
  end

  # supporting method: the total outdoor air of a space per floor area, from its per-person and per-area rates
  def space_outdoor_air_per_area(space)
    dsn_oa = space.designSpecificationOutdoorAir
    return nil if dsn_oa.empty?

    (space.peoplePerFloorArea * dsn_oa.get.outdoorAirFlowperPerson) + dsn_oa.get.outdoorAirFlowperFloorArea
  end

  # the measure changes the model through an HVAC creator spec: every part of it has to be valid and have an effect
  def test_spec_is_valid
    ['LargeOffice_VAV_chiller_boiler', 'Outpatient_VAV_chiller_PFP_boxes'].each do |name|
      model = load_model(models_for_tests.find { |path| File.basename(path, '.osm') == name })
      runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
      air_loops = model.getAirLoopHVACs.select { |air_loop_hvac| HVACDCV.air_loop_ineligibility(air_loop_hvac).nil? }
      refute_empty(air_loops)

      check = OpenstudioStandards::HVAC.check_hvac_spec(model, HVACDCV.dcv_spec(model, air_loops, runner))
      assert(check[:valid], "#{name}: #{check[:errors].join("\n")}")
      assert_empty(check[:warnings])
    end
  end

  # other measures enable DCV on one air loop at a time: the others stay as they are, and no object is added or copied
  def test_enable_dcv_on_one_air_loop
    model = load_model(models_for_tests.find { |path| File.basename(path, '.osm') == 'Outpatient_VAV_chiller_PFP_boxes' })
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    eligible = model.getAirLoopHVACs.select { |air_loop_hvac| HVACDCV.air_loop_ineligibility(air_loop_hvac).nil? }.sort_by { |air_loop_hvac| air_loop_hvac.name.to_s }
    assert_operator(eligible.size, :>, 1)
    count = model.getDesignSpecificationOutdoorAirs.size
    total = eligible.first.thermalZones.flat_map(&:spaces).to_h { |space| [space, space_outdoor_air_per_area(space)] }.compact

    HVACDCV.enable_dcv(model, eligible.first, nil, runner)
    ventilation = eligible.map { |air_loop_hvac| air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.controllerMechanicalVentilation }
    assert(ventilation.first.demandControlledVentilation)
    assert_equal(model.alwaysOnDiscreteSchedule.handle, ventilation.first.availabilitySchedule.handle)
    ventilation.drop(1).each { |controller| refute(controller.demandControlledVentilation) }
    assert_equal(count, model.getDesignSpecificationOutdoorAirs.size)
    outdoor_air_objects(eligible.first).each { |dsn_oa| assert_equal('Sum', dsn_oa.outdoorAirMethod) }
    total.each { |space, before| assert_in_delta(before, space_outdoor_air_per_area(space), 1e-9, "#{space.name} has as much outdoor air as before") }
  end
end
