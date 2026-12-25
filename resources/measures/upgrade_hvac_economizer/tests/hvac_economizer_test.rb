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
require 'comstock-typical'
require 'openstudio/measure/ShowRunnerOutput'
require 'fileutils'
require 'minitest/autorun'
require 'minitest/mock'
require_relative '../measure'
require 'csv'
require_relative '../../../../test/helpers/minitest_helper'

class HVACEconomizerTest < Minitest::Test
  def test_number_of_arguments_and_argument_names
    # this test ensures that the current test is matched to the measure inputs
    test_name = 'test_number_of_arguments_and_argument_names'
    puts "\n######\nTEST:#{test_name}\n######\n"

    # create an instance of the measure
    measure = HVACEconomizer.new

    # make an empty model
    model = OpenStudio::Model::Model.new

    # Get arguments and test that they are what we are expecting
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
    return "#{File.dirname(__FILE__)}/output/#{test_name}"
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
    new_osm_path = "#{run_dir(test_name)}/#{File.basename(osm_path)}"
    FileUtils.cp(osm_path, new_osm_path)
    new_epw_path = "#{run_dir(test_name)}/#{File.basename(epw_path)}"
    FileUtils.cp(epw_path, new_epw_path)
    # create an instance of a runner
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)

    # load the test model
    model = load_model(new_osm_path)

    # set model weather file
    epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(new_epw_path))
    OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
    assert(model.weatherFile.is_initialized)

    # run the measure
    puts "\nAPPLYING MEASURE..."
    measure.run(model, runner, argument_map)
    result = runner.result
    result_success = result.value.valueName == 'Success'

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

  def economizer_available(model)
    economizer_availability = []
    model.getAirLoopHVACs.each do |air_loop_hvac|
      # get airLoopHVACOutdoorAirSystem
      oa_sys = air_loop_hvac.airLoopHVACOutdoorAirSystem
      if oa_sys.is_initialized
        oa_sys = oa_sys.get
      else
        OpenStudio.logFree(OpenStudio::Error, 'openstudio.prototype.Model', "#{air_loop.name} is required to have an economizer, but it has no OA system.")
        next
      end
      # get controller:outdoorair
      oa_control = oa_sys.getControllerOutdoorAir
      # change/check settings: control type
      if oa_control.getEconomizerControlType == 'NoEconomizer'
        economizer_availability << false
      else
        economizer_availability << true
      end
    end
    return economizer_availability.count(true)
  end

  def day_of_year_to_date(year, day_of_year)
    date = Date.new(year, 1, 1) + day_of_year - 1
    month = date.month
    day = date.day
    return month, day
  end

  def run_simulation_and_get_timeseries(model, year, max_doy, num_timesteps_in_hr, timeseriesnames, epw_path = nil, run_dir = "#{Dir.pwd}/output")
    # Make the directory if it doesn't exist
    FileUtils.mkdir_p(run_dir)

    # Load template
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)

    # Initialize runperiod
    begin_month, begin_day = day_of_year_to_date(year, 1)
    end_month, end_day = day_of_year_to_date(year, max_doy)

    # Set runperiod
    model.getYearDescription.setCalendarYear(year)
    model.getRunPeriod.setBeginMonth(begin_month)
    model.getRunPeriod.setBeginDayOfMonth(begin_day)
    model.getRunPeriod.setEndMonth(end_month)
    model.getRunPeriod.setEndDayOfMonth(end_day)
    if num_timesteps_in_hr != 4
      model.getTimestep.setNumberOfTimestepsPerHour(num_timesteps_in_hr)
    end
    model.getSimulationControl.setDoZoneSizingCalculation(false)
    model.getSimulationControl.setDoSystemSizingCalculation(false)
    model.getSimulationControl.setDoPlantSizingCalculation(false)

    # Save model
    osm_name = 'in.osm'
    osw_name = 'in.osw'
    OpenStudio.logFree(OpenStudio::Debug, 'openstudio.model.Model', "Starting simulation here: #{run_dir}.")
    OpenStudio.logFree(OpenStudio::Info, 'openstudio.model.Model', "Started simulation #{run_dir} at #{Time.now.strftime('%T.%L')}")
    osm_path = OpenStudio::Path.new("#{run_dir}/#{osm_name}")
    osw_path = OpenStudio::Path.new("#{run_dir}/#{osw_name}")
    model.save(osm_path, true)

    # Find the weather file
    if epw_path.nil?
      epw_path = OpenstudioStandards::Weather.model_get_full_weather_file_path(model)
      return false if epw_path.empty?

      epw_path = epw_path.get
      # puts epw_path
    end

    # Close current sql file
    model.resetSqlFile
    sql_path = nil

    # Initialize OSW
    begin
      workflow = OpenStudio::WorkflowJSON.new
    rescue NameError
      raise 'Cannot run simulation with OSW approach'
    end

    # Copy the weather file to this directory
    epw_name = 'in.epw'
    begin
      FileUtils.copy(epw_path.to_s, "#{run_dir}/#{epw_name}")
    rescue StandardError
      OpenStudio.logFree(OpenStudio::Error, 'openstudio.model.Model', "Due to limitations on Windows file path lengths, this measure won't work unless your project is located in a directory whose filepath is less than 90 characters long, including slashes.")
      return false
    end

    # Set OSW
    workflow.setSeedFile(osm_name)
    workflow.setWeatherFile(epw_name)
    workflow.saveAs(File.absolute_path(osw_path.to_s))

    # Run simulation
    cli_path = OpenStudio.getOpenStudioCLI
    cmd = "\"#{cli_path}\" run -w \"#{osw_path}\""
    puts cmd
    OpenstudioStandards.run_command(cmd)
    OpenStudio.logFree(OpenStudio::Info, 'openstudio.model.Model', "Finished simulation #{run_dir} at #{Time.now.strftime('%T.%L')}")
    sql_path = OpenStudio::Path.new("#{run_dir}/run/eplusout.sql")

    # Get sql
    sql_file = OpenStudio::SqlFile.new(sql_path)

    # Check available options
    available_env_periods = sql_file.availableEnvPeriods.to_a
    available_time_series = sql_file.availableTimeSeries.to_a
    available_reporting_frequencies = []
    available_env_periods.each do |envperiod|
      sql_file.availableReportingFrequencies(envperiod).to_a.each do |repfreq|
        available_reporting_frequencies << repfreq
      end
    end

    # Hard-code: run period set to 'RUN PERIOD 1'
    envperiod = nil
    raise "options for available_env_periods are not just one: #{available_env_periods}" unless available_env_periods.size == 1

    envperiod = 'RUN PERIOD 1'

    # Hard-code: reporting frequency to zone timestep
    reportingfrequency = 'Zone Timestep'
    unless available_reporting_frequencies.include?(reportingfrequency)
      # puts("### Debugging: Hourly reporting frequency is not available. Use Zone Timestep.")
      reportingfrequency = 'Zone Timestep'
      unless available_reporting_frequencies.include?(reportingfrequency)
        raise "reportingfrequency of #{reportingfrequency} not included in available options: #{available_reporting_frequencies}"
      end
    end

    # Check if timeseries name is available in sql
    timeseriesnames.each do |timeseriesname|
      unless available_env_periods.include?(envperiod)
        raise "envperiod of #{envperiod} not included in available options: #{available_env_periods}"
      end
      # puts("### DEBUGGING: available_time_series = #{available_time_series}")
      unless available_time_series.include?(timeseriesname)
        raise "timeseriesname of #{timeseriesname} not included in available options: #{available_time_series}"
      end
    end

    # Extract timeseries data
    timeseries_results_combined = {}

    timeseriesnames.each do |timeseriesname|
      available_key_values = sql_file.availableKeyValues(envperiod, reportingfrequency, timeseriesname).to_a

      # puts("### ------------------------------------------------")
      # puts("### DEBUGGING: timeseriesname = #{timeseriesname}")
      # puts("### DEBUGGING: available_key_values = #{available_key_values}")

      available_key_values.each do |key_value|
        unless timeseries_results_combined.key?(key_value)
          timeseries_results_combined[key_value] = {}
        end
        timeseries_result = sql_file.timeSeries(envperiod, reportingfrequency, timeseriesname, key_value).get
        vals = []
        elec_vals = timeseries_result.values
        for i in 0..(elec_vals.size - 1)
          vals << elec_vals[i].round(6)
        end
        # raise if vals is empty
        if vals.empty?
          raise 'load profile for the sample run returned empty'
        end

        timeseries_results_combined[key_value][timeseriesname] = vals
      end
    end

    return timeseries_results_combined
  end

  def models_to_test_final_oa_rates
    # suggestion: test all of these models locally but only include one model that can test quickly since the test requires simulation run.
    test_sets = []
    test_sets << { model: 'Outpatient_VAV_economizer_test', weather: 'VA_MANASSAS_724036_12', result: 'Success' }
    return test_sets
  end

  def compare_arrays_with_tolerance(array1, array2, tolerance1, tolerance2)
    # raise if array sizes are different
    return false if array1.length != array2.length

    # Count values that violate tolerance 1
    violations_count = array1.zip(array2).count { |a, b| (a - b).abs > (tolerance1 / 100.0) * a }

    # puts("#################################################################")
    # array1.zip(array2).each do |row|
    #   puts row.join(', ')
    # end
    # puts("#################################################################")

    # Check if the ratio of violations to the total count is within tolerance 2
    violations_ratio = violations_count.to_f / array1.length
    violation_final = violations_ratio > tolerance2 / 100.0

    # Report stats
    puts("### DEBUGGING: violations count = #{violations_count} based on #{tolerance1}% tolerance")
    puts("### DEBUGGING: violations % = #{(violations_ratio * 100).round(3)}% from total of #{array1.length} values")
    puts("### DEBUGGING: violation decision = #{violation_final} based on #{tolerance2}% tolerance")

    return violation_final
  end

  def test_final_oa_rates
    # Define test name
    test_name = 'test_final_oa_rates'
    puts "\n######\nTEST:#{test_name}\n######\n"

    number_of_days_to_test = 365
    number_of_timesteps_in_an_hr_test = 1
    viloation_results = []

    # loop through each model from models_to_test_final_oa_rates and conduct test
    models_to_test_final_oa_rates.each do |set|
      instance_test_name = set[:model]
      puts "instance test name: #{instance_test_name}"
      osm_path = models_for_tests.select { |x| set[:model] == File.basename(x, '.osm') }
      epw_path = epws_for_tests.select { |x| set[:weather] == File.basename(x, '.epw') }
      assert(!osm_path.empty?, "Could not find osm file at #{osm_path}")
      assert(!epw_path.empty?, "Could not find epw file at #{epw_path}")
      osm_path = osm_path[0]
      epw_path = epw_path[0]

      # Initialize variables
      timeseries_results_combined = {}

      # Create an instance of the measure
      measure = HVACEconomizer.new

      # Load the model; only used here for populating arguments
      model = load_model(osm_path)
      arguments = measure.arguments(model)
      argument_map = OpenStudio::Measure::OSArgumentMap.new

      # Set weather
      epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(epw_path))
      OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)

      # Define output vars for simulation before measure implementation
      timeseriesnames = [
        'Air System Outdoor Air Mechanical Ventilation Requested Mass Flow Rate',
        'Air System Outdoor Air Mass Flow Rate'
      ]

      # Add output vars for simulation before measure implementation
      timeseriesnames.each do |out_var_name|
        ov = OpenStudio::Model::OutputVariable.new('ov', model)
        ov.setKeyValue('*')
        ov.setReportingFrequency('timestep')
        ov.setVariableName(out_var_name)
      end

      # Check economizer availability
      economizer_count_before = economizer_available(model)

      # Run simulation prior to measure application
      puts('### DEBUGGING: first simulation prior to measure application')
      timeseries_results_combined_before = run_simulation_and_get_timeseries(model, 2016, number_of_days_to_test, number_of_timesteps_in_an_hr_test, timeseriesnames, epw_path = epw_path, run_dir = "#{run_dir(instance_test_name)}/beforemeasure")
      timeseries_results_combined['before'] = timeseries_results_combined_before

      # puts("### ##########################################################")
      # puts("### DEBUGGING: timeseries_results_combine = #{timeseries_results_combined}")
      # puts("### ##########################################################")

      # Apply the measure to the model
      result = apply_measure_and_run(instance_test_name, measure, argument_map, osm_path, epw_path, run_model: false)
      model = load_model(model_output_path(instance_test_name))

      # Check economizer availability
      economizer_count_after = economizer_available(model)
      assert(economizer_count_after > economizer_count_before)

      # Get EMS variables created by the measure
      li_ems_act_oa_flow = []
      model.getEnergyManagementSystemActuators.each do |ems_actuator|
        li_ems_act_oa_flow << ems_actuator
      end
      model.getEnergyManagementSystemGlobalVariables.each do |glo_var|
        li_ems_act_oa_flow << glo_var
      end

      # Create OutputEnergyManagementSystem object (a 'unique' object) and configure to allow EMS reporting
      output_ems = model.getOutputEnergyManagementSystem
      output_ems.setInternalVariableAvailabilityDictionaryReporting('Verbose')
      output_ems.setEMSRuntimeLanguageDebugOutputLevel('Verbose')
      output_ems.setActuatorAvailabilityDictionaryReporting('Verbose')

      # Create output var for EMS variables
      ems_output_variable_list = []
      li_ems_act_oa_flow.each do |act|
        name = act.name
        ems_act_oa_flow = OpenStudio::Model::EnergyManagementSystemOutputVariable.new(model, act)
        ems_act_oa_flow.setUpdateFrequency('Timestep')
        ems_act_oa_flow.setName("#{name}_ems_outvar")
        ems_output_variable_list << ems_act_oa_flow.name.to_s
      end

      # Add EMS output variables to regular output variables
      ems_output_variable_list.each do |variable|
        output = OpenStudio::Model::OutputVariable.new(variable, model)
        output.setKeyValue('*')
        output.setReportingFrequency('Timestep')
        timeseriesnames << variable
      end

      # Add output vars for simulation after measure implementation
      timeseriesnames.each do |out_var_name|
        ov = OpenStudio::Model::OutputVariable.new('ov', model)
        ov.setKeyValue('*')
        ov.setReportingFrequency('timestep')
        ov.setVariableName(out_var_name)
      end

      # Run simulation after measure application
      puts('### DEBUGGING: second simulation after measure application')
      timeseries_results_combined_after = run_simulation_and_get_timeseries(model, 2016, number_of_days_to_test, number_of_timesteps_in_an_hr_test, timeseriesnames, epw_path = epw_path, run_dir = "#{run_dir(instance_test_name)}/aftermeasure")
      timeseries_results_combined['after'] = timeseries_results_combined_after

      # puts("### ----------------------------------------------------------------------------")
      # puts("### DEBUGGING: timeseries_results_combined = #{timeseries_results_combined}")
      # puts("### ----------------------------------------------------------------------------")

      # Get unique identifier names
      unique_identifiers = timeseries_results_combined.values.flat_map(&:keys).uniq

      # Define interested output var name
      output_var_name = 'Air System Outdoor Air Mass Flow Rate'

      # Compare output var results before and after the measure
      unique_identifiers.each do |identifier|
        # skip if the output var key is EMS
        next if identifier == 'EMS'

        puts('### ----------------------------------------------------------------------------')
        puts("### DEBUGGING: identifier = #{identifier}")

        # get reference string for string match
        identifier_lowercase = identifier.gsub(' ', '_').downcase

        # get output var timeseries
        timeseries_outputvar_before = []
        timeseries_outputvar_after = []
        unless identifier == 'EMS'
          timeseries_outputvar_before = timeseries_results_combined['before'][identifier][output_var_name]
          timeseries_outputvar_after = timeseries_results_combined['after'][identifier][output_var_name]
        end

        # get reference (ems actuator) timeseries
        timeseries_reference = []
        timeseries_outputvar_ems_actuator = []
        timeseries_results_combined['after']['EMS'].keys.each do |output_var_ems|
          output_var_ems_lowercase = output_var_ems.downcase
          if (output_var_ems_lowercase.include?(identifier_lowercase)) & (output_var_ems_lowercase.include?('dummy_debugging'))
            timeseries_reference = timeseries_results_combined['after']['EMS'][output_var_ems]
          end
          if (output_var_ems_lowercase.include?(identifier_lowercase)) & (output_var_ems_lowercase.include?('act_oa_flow_'))
            timeseries_outputvar_ems_actuator = timeseries_results_combined['after']['EMS'][output_var_ems]
          end
        end
        puts("### DEBUGGING: length before applying measure | #{output_var_name} = #{timeseries_outputvar_before.size}")
        puts("### DEBUGGING: length after applying measure | #{output_var_name} = #{timeseries_outputvar_after.size}")
        puts("### DEBUGGING: length ems actuator = #{timeseries_outputvar_ems_actuator.size}")
        puts("### DEBUGGING: length dummy reference = #{timeseries_reference.size}")

        # Get indices of interest (when OA is forced to minimum)
        indices_of_interest = timeseries_reference.each_index.select { |i| timeseries_reference[i] == 1 } # 0 = ems not actuated | 1 = ems actuated (i.e., forced to minimum)
        puts("### DEBUGGING: number of times actuator override (= disable economizing) = #{indices_of_interest.size}")

        # Get filtered output vars
        timeseries_outputvar_before = timeseries_outputvar_before.values_at(*indices_of_interest)
        timeseries_outputvar_after = timeseries_outputvar_after.values_at(*indices_of_interest)
        timeseries_outputvar_ems_actuator = timeseries_outputvar_ems_actuator.values_at(*indices_of_interest)
        timeseries_reference = timeseries_reference.values_at(*indices_of_interest)
        puts("### DEBUGGING: length before applying measure | #{output_var_name} (filtered) = #{timeseries_outputvar_before.size}")
        puts("### DEBUGGING: length after applying measure | #{output_var_name} (filtered) = #{timeseries_outputvar_after.size}")
        puts("### DEBUGGING: length ems actuator (filtered) = #{timeseries_outputvar_ems_actuator.size}")
        puts("### DEBUGGING: length dummy reference (filtered) = #{timeseries_reference.size}")
        combined_pairs = timeseries_outputvar_before.zip(timeseries_outputvar_ems_actuator, timeseries_reference).map { |elements| elements.join(', ') }
        puts("### DEBUGGING: unique pairs (filtered) [timeseries_outputvar_before, timeseries_outputvar_ems_actuator, timeseries_reference] = #{combined_pairs.uniq}")

        # check violation with tolerance
        viloation_results << compare_arrays_with_tolerance(timeseries_outputvar_before, timeseries_outputvar_ems_actuator, 0.5, 1)
      end
      puts('### ----------------------------------------------------------------------------')
      puts("### DEBUGGING: viloation_results = #{viloation_results}")
      puts('### ----------------------------------------------------------------------------')
      assert(viloation_results.include?(true) == false)
    end
  end

  # create an array of hashes with model name, weather, and expected result
  def models_to_test
    test_sets = []
    test_sets << { model: 'PVAV_gas_heat_electric_reheat_4A', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'Success' }
    test_sets << { model: 'Baseboard_electric_heat_3B', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'PSZ-AC_with_gas_coil_heat_3B', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'Success' }
    test_sets << { model: 'Residential_AC_with_electric_baseboard_heat_3B', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'Residential_heat_pump_3B', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'DOAS_wshp_gshp_3A', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'NA' }
    test_sets << { model: 'Outpatient_VAV_chiller_PFP_boxes', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'Success' }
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
      measure = HVACEconomizer.new

      # load the model; only used here for populating arguments
      model = load_model(osm_path)

      # set arguments here; will vary by measure
      arguments = measure.arguments(model)
      argument_map = OpenStudio::Measure::OSArgumentMap.new

      # Set weather
      epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(epw_path))
      OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)

      # Apply the measure to the model and optionally run the model
      result = apply_measure_and_run(instance_test_name, measure, argument_map, osm_path, epw_path, run_model: false)

      # check the measure result; result values will equal Success, Fail, or Not Applicable
      # also check the amount of warnings, info, and error messages
      # use if or case statements to change expected assertion depending on model characteristics
      assert(result.value.valueName == set[:result])
    end
  end

  # The tests below work on small models made here, with one zone and one cooling coil for each air loop and every flow
  # hard sized, so that they need no weather file, no sizing run and no simulation.

  # a model with a climate zone and nothing else
  def model_in_climate_zone(value, institution: 'ASHRAE')
    model = OpenStudio::Model::Model.new
    model.getClimateZones.setClimateZone(institution, value)
    return model
  end

  # adds a zone with an air loop of outdoor air system and cooling coil. The coil can also be a unitary system.
  # Limits on the controller are ones a baseline may have left, so that a test sees which of them the measure clears
  def add_air_loop(model, name, coil: OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model), min_oa_m3s: 0.5, design_flow_m3s: 2.0, limit_type: 'FixedMinimum')
    air_loop = OpenStudio::Model::AirLoopHVAC.new(model)
    air_loop.setName(name)
    air_loop.setDesignSupplyAirFlowRate(design_flow_m3s) unless design_flow_m3s.nil?
    zone = OpenStudio::Model::ThermalZone.new(model)
    zone.setName("#{name} Zone")
    air_loop.addBranchForZone(zone, OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule).to_StraightComponent)
    unless coil.nil?
      coil.setName("#{name} Cooling")
      assert(coil.addToNode(air_loop.supplyOutletNode), "could not add #{coil.iddObjectType.valueName} to an air loop")
    end

    controller = OpenStudio::Model::ControllerOutdoorAir.new(model)
    controller.setName("#{name} OA Controller")
    min_oa_m3s.nil? ? controller.autosizeMinimumOutdoorAirFlowRate : controller.setMinimumOutdoorAirFlowRate(min_oa_m3s)
    controller.setMaximumOutdoorAirFlowRate(design_flow_m3s) unless design_flow_m3s.nil?
    controller.setMinimumLimitType(limit_type)
    schedule = OpenStudio::Model::ScheduleConstant.new(model)
    schedule.setName("#{name} Min OA Sch")
    controller.setMinimumOutdoorAirSchedule(schedule)
    controller.setEconomizerControlType('NoEconomizer')
    controller.setEconomizerMaximumLimitDryBulbTemperature(12.8)
    controller.setEconomizerMaximumLimitEnthalpy(50_000.0)
    controller.setEconomizerMaximumLimitDewpointTemperature(9.0)
    controller.setEconomizerMinimumLimitDryBulbTemperature(2.0)
    controller.setLockoutType('LockoutWithCompressor')
    assert(OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, controller).addToNode(air_loop.supplyInletNode))
    return air_loop
  end

  def oa_controller_of(air_loop)
    return air_loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
  end

  # type and limits of the economizer of an air loop: [type, dry bulb C, enthalpy J/kg, dewpoint C, minimum dry bulb C]
  def economizer_of(air_loop)
    controller = oa_controller_of(air_loop)
    limits = [controller.getEconomizerMaximumLimitDryBulbTemperature, controller.getEconomizerMaximumLimitEnthalpy,
              controller.getEconomizerMaximumLimitDewpointTemperature, controller.getEconomizerMinimumLimitDryBulbTemperature]
    return [controller.getEconomizerControlType] + limits.map { |limit| limit.is_initialized ? limit.get.round(3) : nil }
  end

  # applies the measure to a model in memory
  def apply_to(model)
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    HVACEconomizer.new.run(model, runner, OpenStudio::Measure::OSArgumentMap.new)
    return runner.result
  end

  # the program that acts on the outdoor air controller of an air loop, found through its actuator and not by name
  def economizer_program(model, air_loop)
    controller = oa_controller_of(air_loop)
    actuators = model.getEnergyManagementSystemActuators.select { |act| act.actuatedComponent.is_initialized && act.actuatedComponent.get.handle == controller.handle }
    assert_equal(1, actuators.size, "actuators of #{controller.name}")
    assert_equal(['Outdoor Air Controller', 'Air Mass Flow Rate'], [actuators[0].actuatedComponentType, actuators[0].actuatedComponentControlType])
    programs = model.getEnergyManagementSystemPrograms.select { |program| program_lines(model, program).any? { |line| line.start_with?("SET #{actuators[0].name.get} = @Max") } }
    assert_equal(1, programs.size, "programs that drive #{controller.name}")
    managers = model.getEnergyManagementSystemProgramCallingManagers.select { |manager| manager.programs.any? { |program| program.handle == programs[0].handle } }
    assert_equal(['InsideHVACSystemIterationLoop'], managers.map(&:callingPoint))
    return programs[0], actuators[0]
  end

  # the lines of a program with the names of objects in place of the handles OpenStudio stores
  def program_lines(model, program)
    return program.lines.map { |line| line.strip.gsub(/\{\h{8}-[\h-]{27}\}/) { |handle| model.getModelObject(OpenStudio.toUUID(handle)).get.nameString } }
  end

  # Runs the program of an air loop with the given values of what it reads, and returns the mass flow rate it holds the
  # outdoor air at, or nil when it leaves the controller alone. What a sensor is called does not matter here, only what it
  # reads: the values are looked up by output variable and key. A name that no object has is an error.
  #
  # The values are a kg/s flow, a W cooling rate, or a fraction. The defaults are an economizer that is open with no cooling load
  def held_outdoor_air(model, air_loop, coil_name, economizer: 1, cooling_w: 0.0, requested: 0.3, schedule: 1.0, supply: 2.0, return_flow: 2.0, mixed: 2.0, controller_min: 0.6)
    controller = oa_controller_of(air_loop)
    loop_name = air_loop.name.get
    readings = {
      ['Cooling Coil Total Cooling Rate', coil_name] => cooling_w,
      ['Air System Outdoor Air Mechanical Ventilation Requested Mass Flow Rate', loop_name] => requested,
      ['Air System Outdoor Air Economizer Status', loop_name] => economizer,
      ['Air System Mixed Air Mass Flow Rate', loop_name] => mixed,
      ['Schedule Value', controller.minimumOutdoorAirSchedule.get.name.get] => schedule,
      ['System Node Mass Flow Rate', air_loop.supplyOutletNode.name.get] => supply,
      ['System Node Mass Flow Rate', air_loop.demandOutletNode.name.get] => return_flow
    }
    values = {}
    model.getEnergyManagementSystemSensors.each { |sensor| values[sensor.name.get.downcase] = readings[[sensor.outputVariableOrMeterName, sensor.keyName]] }
    model.getEnergyManagementSystemInternalVariables.each do |variable|
      values[variable.name.get.downcase] = controller_min if [variable.internalDataType, variable.internalDataIndexKeyName] == ['Outdoor Air Controller Minimum Mass Flow Rate', controller.name.get]
    end
    (model.getEnergyManagementSystemActuators.to_a + model.getEnergyManagementSystemGlobalVariables.to_a).each { |object| values[object.name.get.downcase] = 0.0 }

    program, actuator = economizer_program(model, air_loop)
    ruby = program_lines(model, program).map do |line|
      next 'end' if line == 'ENDIF'
      next 'else' if line == 'ELSE'

      expression = ->(text) { text.sub(/@Max (\S+) (\S+)/, '[\1, \2].max').gsub(/[A-Za-z_]\w*/) { |word| %w[max].include?(word) ? word : (word == 'Null' ? 'nil' : "values.fetch('#{word.downcase}')") } }
      if line =~ /\ASET (\w+) = (.*)\z/
        "values['#{Regexp.last_match(1).downcase}'] = #{expression.call(Regexp.last_match(2))}"
      elsif line =~ /\AIF (.*)\z/
        "if #{expression.call(Regexp.last_match(1))}"
      else
        flunk("a program line this test does not know: #{line}")
      end
    end
    eval(ruby.join("\n"), binding, __FILE__, __LINE__) # rubocop:disable Security/Eval
    return values[actuator.name.get.downcase]
  end

  # what the program of an air loop has to do, with a controller minimum of 0.6 kg/s
  def assert_economizes_only_when_cooling(model, air_loop, coil_name)
    held = ->(**values) { held_outdoor_air(model, air_loop, coil_name, **values) }
    assert_in_delta(0.6, held.call, 1e-9, "#{air_loop.name}: economizer open without a cooling load, held at the minimum")
    assert_nil(held.call(cooling_w: 100.0), "#{air_loop.name}: economizer open with a cooling load, left alone")
    assert_nil(held.call(economizer: 0), "#{air_loop.name}: economizer closed, left alone")
    assert_in_delta(0.9, held.call(requested: 0.9), 1e-9, "#{air_loop.name}: ventilation request above the minimum")
    assert_in_delta(0.0, held.call(schedule: 0.0), 1e-9, "#{air_loop.name}: outdoor air scheduled off")
    assert_in_delta(0.8, held.call(return_flow: 1.2), 1e-9, "#{air_loop.name}: zone exhaust above the minimum")
    assert_in_delta(0.8, held.call(return_flow: 1.2, schedule: 0.0), 1e-9, "#{air_loop.name}: zone exhaust with outdoor air scheduled off")
  end

  # 90.1-2019 table 6.5.1.1.3: differential enthalpy with a 75F limit in the humid climates 0A to 4A, differential dry bulb elsewhere.
  # The limits a baseline left on the controller must not stay, as they would shut the economizer off early.
  def test_economizer_type_and_limits
    enthalpy = ['DifferentialEnthalpy', 23.889, nil, nil, nil] # 75F
    dry_bulb = ['DifferentialDryBulb', nil, nil, nil, nil]
    { '1A' => enthalpy, '4A' => enthalpy, 'ASHRAE 169-2013-2A' => enthalpy, '3B' => dry_bulb, '5A' => dry_bulb, '7' => dry_bulb }.each do |climate_zone, expected|
      model = model_in_climate_zone(climate_zone)
      air_loop = add_air_loop(model, 'RTU 1')
      controller = oa_controller_of(air_loop)
      schedule = controller.minimumOutdoorAirSchedule.get.handle
      result = apply_to(model)
      assert_equal('Success', result.value.valueName)
      assert_equal(expected, economizer_of(air_loop), "climate zone #{climate_zone}")
      assert_equal('LockoutWithHeating', controller.getLockoutType)
      # the rest of the controller stays
      assert_equal([0.5, 2.0, 'FixedMinimum', 'ModulateFlow'],
                   [controller.minimumOutdoorAirFlowRate.get, controller.maximumOutdoorAirFlowRate.get, controller.getMinimumLimitType, controller.getEconomizerControlActionType])
      assert_equal(schedule, controller.minimumOutdoorAirSchedule.get.handle)
    end

    model = model_in_climate_zone('8', institution: 'CEC')
    air_loop = add_air_loop(model, 'RTU 1')
    assert_equal('Success', apply_to(model).value.valueName)
    assert_equal(dry_bulb, economizer_of(air_loop), 'California climate zone 8')
  end

  # The standard this measure uses gives one of the two differential types. The others are handled in case it changes,
  # which this imitates. Limits of the types: 90.1-2019 data for climate zone 5A (70F), 28 Btu/lb, 75F and a dewpoint of 55F
  def test_fixed_economizer_types
    { 'FixedDryBulb' => ['FixedDryBulb', 21.111, 50_000.0, 9.0, nil],
      'FixedEnthalpy' => ['FixedEnthalpy', 12.8, 65_128.0, 9.0, nil],
      'FixedDewPointAndDryBulb' => ['FixedDewPointAndDryBulb', 23.889, 50_000.0, 12.778, nil],
      'NoEconomizer' => ['NoEconomizer', 12.8, 50_000.0, 9.0, nil] }.each do |type, expected|
      model = model_in_climate_zone('5A')
      air_loop = add_air_loop(model, 'RTU 1')
      override = Module.new { define_method(:model_economizer_type) { |*_args| type } }
      patched = Standard.build('ComStock 90.1-2019').extend(override)
      result = Standard.stub(:build, patched) { apply_to(model) }
      assert_equal('Success', result.value.valueName)
      economizer_of(air_loop).zip(expected).each { |actual, value| value.is_a?(Float) ? assert_in_delta(value, actual, 1.0e-4 * value.abs + 1e-3, type) : assert_equal([value], [actual], type) }
      assert_equal(type == 'NoEconomizer' ? 0 : 1, model.getEnergyManagementSystemPrograms.size, type)
    end
  end

  # Air loops the measure is not for, beside two it is for
  def test_which_air_loops_get_an_economizer
    model = model_in_climate_zone('3B')
    changed = [add_air_loop(model, 'RTU 1'), add_air_loop(model, 'RTU 2')]
    left_alone = {}

    left_alone['has an existing FixedDryBulb economizer'] = existing = add_air_loop(model, 'RTU with economizer')
    oa_controller_of(existing).setEconomizerControlType('FixedDryBulb')
    left_alone['is a DOAS system'] = doas = add_air_loop(model, 'DOAS')
    doas.sizingSystem.setTypeofLoadtoSizeOn('VentilationRequirement')
    left_alone['is a evaporative cooler'] = direct = add_air_loop(model, 'Direct evap')
    assert(OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(model, model.alwaysOnDiscreteSchedule).addToNode(direct.supplyOutletNode))
    indirect = add_air_loop(model, 'Indirect evap')
    assert(OpenStudio::Model::EvaporativeCoolerIndirectResearchSpecial.new(model).addToNode(indirect.supplyOutletNode))
    left_alone['is a data center CRAC/CRAH'] = crac = add_air_loop(model, 'Zone 1 CRAC')
    # a data center by what is in its zone, not by its name
    server_room = add_air_loop(model, 'Server room unit')
    space = OpenStudio::Model::Space.fromFloorPrint([[0, 0], [0, 10], [10, 10], [10, 0]].map { |x, y| OpenStudio::Point3d.new(x, y, 0) }, 3, model).get
    space.setThermalZone(server_room.thermalZones[0])
    space_type = OpenStudio::Model::SpaceType.new(model)
    space_type.setStandardsSpaceType('DataCenter')
    space_type.setElectricEquipmentPowerPerFloorArea(1000.0)
    space.setSpaceType(space_type)
    no_outdoor_air = add_air_loop(model, 'Recirculating')
    no_outdoor_air.airLoopHVACOutdoorAirSystem.get.remove

    before = [existing, doas, direct, indirect, crac, server_room].map { |air_loop| [air_loop, oa_controller_of(air_loop).to_s] }
    result = apply_to(model)
    assert_equal('Success', result.value.valueName)
    assert_equal('Out of 9 air loops, 1 do not have outdoor air, 1 are DOAS systems, and 1 have existing economizers, leaving 2 eligible for an economizer.', result.stepInitialCondition.get)
    assert_equal('Added 2 to the model.', result.stepFinalCondition.get)

    changed.each { |air_loop| assert_equal('DifferentialDryBulb', economizer_of(air_loop)[0], air_loop.name.get) }
    before.each { |air_loop, controller| assert_equal(controller, oa_controller_of(air_loop).to_s, "#{air_loop.name} is changed") }
    messages = result.stepInfo.to_a
    left_alone.each { |reason, air_loop| assert(messages.any? { |message| message.start_with?("Air loop #{air_loop.name} #{reason}") }, "no message that #{air_loop.name} #{reason}") }
    assert(messages.any? { |message| message.include?('Recirculating does not have outdoor air') })

    # a program, a manager, an actuator, a variable for each of the two, and no EMS object for the others
    assert_equal([2, 2, 2, 2, 2, 12], [model.getEnergyManagementSystemPrograms, model.getEnergyManagementSystemProgramCallingManagers, model.getEnergyManagementSystemActuators,
                                       model.getEnergyManagementSystemGlobalVariables, model.getEnergyManagementSystemInternalVariables, model.getEnergyManagementSystemSensors].map(&:size))
    assert_equal(changed.map { |air_loop| oa_controller_of(air_loop).handle.to_s }.sort, model.getEnergyManagementSystemActuators.map { |act| act.actuatedComponent.get.handle.to_s }.sort)

    # a second time there is nothing left to do
    result = apply_to(model)
    assert_equal('NA', result.value.valueName)
    assert_equal(2, model.getEnergyManagementSystemPrograms.size)
  end

  # Each kind of cooling coil, on the air loop or in a unitary system: the program has to read the coil of its own air loop
  def test_ems_reads_the_cooling_coil_of_each_kind_of_system
    model = model_in_climate_zone('4A')
    water_to_air = OpenStudio::Model::CoilCoolingWaterToAirHeatPumpEquationFit.new(model)
    unitary = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
    unitary.setCoolingCoil(water_to_air)
    multispeed = OpenStudio::Model::CoilCoolingDXMultiSpeed.new(model)
    multispeed_unitary = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
    multispeed_unitary.setCoolingCoil(multispeed)

    # name of the system => [what stands on the air loop, the coil when it is inside a unit]
    assert_ems_reads_coils(model,
                           'Single speed' => [OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model)], 'Two speed' => [OpenStudio::Model::CoilCoolingDXTwoSpeed.new(model)],
                           'Variable speed' => [OpenStudio::Model::CoilCoolingDXVariableSpeed.new(model)], 'Water' => [OpenStudio::Model::CoilCoolingWater.new(model)],
                           'Water to air unitary' => [unitary, water_to_air], 'Multispeed unitary' => [multispeed_unitary, multispeed])
  end

  # With several cooling coils the last one in the air stream counts, whatever its kind
  def test_ems_reads_the_last_of_several_cooling_coils
    model = model_in_climate_zone('4A')
    { 'Water first' => [OpenStudio::Model::CoilCoolingWater.new(model), OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model)],
      'DX first' => [OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model), OpenStudio::Model::CoilCoolingWater.new(model)] }.each do |name, (first, last)|
      air_loop = add_air_loop(model, name, coil: first)
      last.setName("#{name} Last Coil")
      assert(last.addToNode(air_loop.supplyOutletNode))
    end
    assert_equal('Success', apply_to(model).value.valueName)
    model.getAirLoopHVACs.each { |air_loop| assert_economizes_only_when_cooling(model, air_loop, "#{air_loop.name} Last Coil") }
  end

  # The older kinds of units, which no ComStock model has
  def test_ems_reads_the_cooling_coil_of_older_units
    model = model_in_climate_zone('4A')
    on = model.alwaysOnDiscreteSchedule
    fan = -> { OpenStudio::Model::FanOnOff.new(model, on) }
    electric = -> { OpenStudio::Model::CoilHeatingElectric.new(model, on) }
    coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model)
    heat_pump = OpenStudio::Model::AirLoopHVACUnitaryHeatPumpAirToAir.new(model, on, fan.call, OpenStudio::Model::CoilHeatingDXSingleSpeed.new(model), coil, electric.call)
    multispeed_coil = OpenStudio::Model::CoilCoolingDXMultiSpeed.new(model)
    multispeed_heat_pump = OpenStudio::Model::AirLoopHVACUnitaryHeatPumpAirToAirMultiSpeed.new(model, fan.call, OpenStudio::Model::CoilHeatingDXMultiSpeed.new(model), multispeed_coil, electric.call)
    bypass_coil = OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model)
    bypass = OpenStudio::Model::AirLoopHVACUnitaryHeatCoolVAVChangeoverBypass.new(model, fan.call, bypass_coil, electric.call)
    assert_ems_reads_coils(model, 'Heat pump' => [heat_pump, coil], 'Multispeed heat pump' => [multispeed_heat_pump, multispeed_coil], 'Changeover bypass' => [bypass, bypass_coil])
  end

  # applies the measure to an air loop for each of the systems, and checks that its program follows its own coil
  def assert_ems_reads_coils(model, systems)
    systems.each { |name, (_on_loop, inside)| inside&.setName("#{name} Coil") }
    air_loops = systems.to_h { |name, (on_loop, _inside)| [name, add_air_loop(model, name, coil: on_loop)] }
    result = apply_to(model)
    assert_equal('Success', result.value.valueName)
    assert_equal("Added #{systems.size} to the model.", result.stepFinalCondition.get)
    systems.each { |name, (_on_loop, inside)| assert_economizes_only_when_cooling(model, air_loops[name], inside ? "#{name} Coil" : "#{name} Cooling") }
  end

  # The minimum the program holds: the controller's own on a loop with a fixed minimum, its share of the airflow of the moment on a proportional one
  def test_ems_minimum_outdoor_air
    model = model_in_climate_zone('4A')
    fixed = add_air_loop(model, 'Fixed', min_oa_m3s: 0.5, design_flow_m3s: 2.0)
    proportional = add_air_loop(model, 'Proportional', min_oa_m3s: 0.3, design_flow_m3s: 2.0, limit_type: 'ProportionalMinimum')
    no_design_flow = add_air_loop(model, 'Proportional without design flow', min_oa_m3s: 0.3, design_flow_m3s: nil, limit_type: 'ProportionalMinimum')
    no_minimum = add_air_loop(model, 'No minimum', min_oa_m3s: nil)
    result = apply_to(model)
    assert_equal('Success', result.value.valueName)

    values = { requested: 0.0, controller_min: 0.6 }
    assert_in_delta(0.6, held_outdoor_air(model, fixed, 'Fixed Cooling', mixed: 1.0, **values), 1e-9)
    # 0.3 / 2.0 = 15% of the mixed air
    assert_in_delta(0.15, held_outdoor_air(model, proportional, 'Proportional Cooling', mixed: 1.0, **values), 1e-6)
    assert_in_delta(0.36, held_outdoor_air(model, proportional, 'Proportional Cooling', mixed: 2.4, **values), 1e-6)
    assert_in_delta(0.075, held_outdoor_air(model, proportional, 'Proportional Cooling', mixed: 1.0, schedule: 0.5, **values), 1e-6)
    assert_in_delta(0.6, held_outdoor_air(model, no_design_flow, 'Proportional without design flow Cooling', mixed: 1.0, **values), 1e-9)

    # the size is read from the controller. A model without it is warned about
    messages = result.stepInfo.to_a
    assert_includes(messages, 'Fixed OA Controller: minimum outdoor air flow rate extracted from the model = 0.5 m3/sec')
    assert_includes(messages, 'Proportional OA Controller: minimum outdoor air flow rate extracted from the model = 0.3 m3/sec')
    warnings = result.stepWarnings.to_a
    assert_equal(1, warnings.size)
    assert_match(/cannot get minimum outdoor air flow rate from No minimum OA Controller/, warnings[0])
    assert_equal('DifferentialEnthalpy', economizer_of(no_minimum)[0])
  end

  # What the measure cannot do without is an error that says what is missing, and comes before anything is changed
  def assert_refused(model, message)
    model.getClimateZones # reading the climate zone makes this object
    before = model.objects.map(&:to_s).sort
    result = apply_to(model)
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.match?(message) }, "no error like #{message}: #{result.stepErrors.to_a}")
    assert_equal(before, model.objects.map(&:to_s).sort, 'the model is changed')
  end

  def test_missing_climate_zone
    model = OpenStudio::Model::Model.new
    add_air_loop(model, 'RTU 1')
    assert_refused(model, /Unable to determine climate zone/)
  end

  def test_missing_minimum_outdoor_air_schedule
    model = model_in_climate_zone('4A')
    add_air_loop(model, 'RTU 1')
    oa_controller_of(add_air_loop(model, 'RTU 2')).resetMinimumOutdoorAirSchedule
    assert_refused(model, /cannot get minimum outdoor air schedule from RTU 2 OA Controller/)
  end

  def test_unknown_cooling_coil
    model = model_in_climate_zone('4A')
    add_air_loop(model, 'RTU 1')
    add_air_loop(model, 'RTU 2', coil: OpenStudio::Model::CoilCoolingDXTwoStageWithHumidityControlMode.new(model))
    assert_refused(model, /cannot read the cooling load of air loop RTU 2: .* does not know the type of its cooling coil RTU 2 Cooling \(OS:Coil:Cooling:DX:TwoStageWithHumidityControlMode\)/)
  end

  # Cooled beams are the only cooling of the air loop
  def test_cooling_coil_in_air_terminals
    model = model_in_climate_zone('4A')
    air_loop = add_air_loop(model, 'Beams', coil: nil)
    zone = OpenStudio::Model::ThermalZone.new(model)
    beam = OpenStudio::Model::AirTerminalSingleDuctConstantVolumeCooledBeam.new(model, model.alwaysOnDiscreteSchedule, OpenStudio::Model::CoilCoolingCooledBeam.new(model))
    assert(air_loop.addBranchForZone(zone, beam.to_StraightComponent))
    assert_refused(model, /cannot read the cooling load of air loop Beams: its only cooling coils are in the air terminals/)
  end

  # A furnace has no cooling to save
  def test_no_cooling_coil
    model = model_in_climate_zone('4A')
    furnace = add_air_loop(model, 'Furnace', coil: OpenStudio::Model::CoilHeatingGas.new(model))
    before = oa_controller_of(furnace).to_s
    assert_equal('NA', apply_to(model).value.valueName)

    cooled = add_air_loop(model, 'RTU 1')
    result = apply_to(model)
    assert_equal('Success', result.value.valueName)
    assert_includes(result.stepInfo.to_a, 'Air loop Furnace has no cooling coil and cannot economize.')
    assert_equal('Added 1 to the model.', result.stepFinalCondition.get)
    assert_equal(before, oa_controller_of(furnace).to_s)
    assert_economizes_only_when_cooling(model, cooled, 'RTU 1 Cooling')
  end

  # Air loops whose names become the same once they are EMS names: no program may end up reading another air loop
  def test_ems_names_that_would_be_the_same
    model = model_in_climate_zone('4A')
    ['AHU-1', 'AHU 1'].each { |name| add_air_loop(model, name) }
    result = apply_to(model)
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.match?(/ems_AHU_1' was not applied/) }, result.stepErrors.to_a.to_s)
  end

  # A hospital with VAV systems, chilled water coils and zone exhaust fans, with the 12.8C limit on its controllers that
  # stands for a non-integrated economizer. The model of test_final_oa_rates, without the simulations
  def test_vav_system_with_chilled_water_coils
    osm_path = models_for_tests.find { |path| File.basename(path, '.osm') == 'Outpatient_VAV_economizer_test' }
    model = load_model(osm_path)
    without = model.getAirLoopHVACs.select { |air_loop| air_loop.airLoopHVACOutdoorAirSystem.is_initialized && economizer_of(air_loop)[0] == 'NoEconomizer' }
    refute_empty(without)
    result = apply_to(model)
    assert_equal('Success', result.value.valueName)
    assert_equal("Added #{without.size} to the model.", result.stepFinalCondition.get)
    without.each do |air_loop|
      assert_includes([['DifferentialEnthalpy', 23.889, nil, nil, nil], ['DifferentialDryBulb', nil, nil, nil, nil]], economizer_of(air_loop))
      coils = air_loop.supplyComponents.select { |component| component.to_CoilCoolingWater.is_initialized || component.to_CoilCoolingDXTwoSpeed.is_initialized }
      assert_equal(1, coils.size)
      assert_economizes_only_when_cooling(model, air_loop, coils[0].name.get)
    end
  end
end
