# frozen_string_literal: true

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
require 'json'

class UpgradeHvacRtuAdvTest < Minitest::Test
  def setup
    @runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
  end

  def test_get_capacity_category
    puts('### DEBUGGING: test_get_capacity_category')

    # test: zero input
    rated_capacity_w = 0
    label_curve, label_category = UpgradeHvacRtuAdv.get_capacity_category(@runner, rated_capacity_w)
    puts("--- DEBUGGING: label_curve = #{label_curve}, label_category = #{label_category}")
    assert_nil(label_curve)
    assert_nil(label_category)

    # test: small unit
    rated_capacity_w = 30000
    label_curve, label_category = UpgradeHvacRtuAdv.get_capacity_category(@runner, rated_capacity_w)
    puts("--- DEBUGGING: label_curve = #{label_curve}, label_category = #{label_category}")
    assert_equal('0_11', label_curve)
    assert_equal('small_unit', label_category)

    # test: medium unit
    rated_capacity_w = 60000
    label_curve, label_category = UpgradeHvacRtuAdv.get_capacity_category(@runner, rated_capacity_w)
    puts("--- DEBUGGING: label_curve = #{label_curve}, label_category = #{label_category}")
    assert_equal('11_20', label_curve)
    assert_equal('medium_unit', label_category)

    # test: large unit
    rated_capacity_w = 120000
    label_curve, label_category = UpgradeHvacRtuAdv.get_capacity_category(@runner, rated_capacity_w)
    puts("--- DEBUGGING: label_curve = #{label_curve}, label_category = #{label_category}")
    assert_equal('20_9999', label_curve)
    assert_equal('large_unit', label_category)
  end

  def test_get_stage_category
    puts('### DEBUGGING: test_get_stage_category')

    # test: zero input
    stage_number = 0
    label_stage = UpgradeHvacRtuAdv.get_stage_category(@runner, stage_number)
    puts("--- DEBUGGING: label_stage = #{label_stage}")
    assert_nil(label_stage)

    # test: 1
    stage_number = 1
    label_stage = UpgradeHvacRtuAdv.get_stage_category(@runner, stage_number)
    puts("--- DEBUGGING: label_stage = #{label_stage}")
    assert_equal('low_stage', label_stage)

    # test: 2
    stage_number = 2
    label_stage = UpgradeHvacRtuAdv.get_stage_category(@runner, stage_number)
    puts("--- DEBUGGING: label_stage = #{label_stage}")
    assert_equal('medium_stage', label_stage)

    # test: 3
    stage_number = 3
    label_stage = UpgradeHvacRtuAdv.get_stage_category(@runner, stage_number)
    puts("--- DEBUGGING: label_stage = #{label_stage}")
    assert_equal('high_stage', label_stage)

    # test: 4
    stage_number = 4
    label_stage = UpgradeHvacRtuAdv.get_stage_category(@runner, stage_number)
    puts("--- DEBUGGING: label_stage = #{label_stage}")
    assert_nil(label_stage)
  end

  # m3/s per W of 1 cfm/ton
  def m_3_per_s_per_w_per_cfm_per_ton
    OpenStudio.convert(OpenStudio.convert(1.0, 'cfm', 'm^3/s').get, 'W', 'ton').get
  end

  # A stage's rated sensible heat ratio is EnergyPlus' relation for autosized DX cooling coils: 0.676 at 300 cfm/ton,
  # 0.798 at 450 cfm/ton, linear between and held at those values outside.
  def test_stage_rated_shr
    puts('### DEBUGGING: test_stage_rated_shr')
    capacity_w = 10_000.0
    { 250 => 0.676, 300 => 0.676, 350 => 0.717, 400 => 0.758, 450 => 0.798, 600 => 0.798 }.each do |cfm_per_ton, expected|
      airflow_m_3_per_s = cfm_per_ton * m_3_per_s_per_w_per_cfm_per_ton * capacity_w
      shr = UpgradeHvacRtuAdv.stage_rated_shr(airflow_m_3_per_s, capacity_w)
      puts("--- DEBUGGING: #{cfm_per_ton} cfm/ton shr = #{shr}")
      assert_in_delta(expected, shr, 0.001, "SHR at #{cfm_per_ton} cfm/ton")
    end
  end

  # Cooling stage airflows and capacities. No stage may move less air than the unit's minimum airflow; a lower stage
  # that the minimum pushes above 450 cfm/ton gets more capacity, or is removed when that takes more than 65% of the
  # step to the next stage. The medium stage is always kept.
  # Each case: [rated cfm/ton, minimum airflow over the rated airflow] and, by stage, the expected
  # [airflow over the rated airflow, capacity over the rated capacity].
  def test_cooling_stage_flows_and_capacities
    puts('### DEBUGGING: test_cooling_stage_flows_and_capacities')
    measure = UpgradeHvacRtuAdv.new
    capacity_w = 35_000.0
    cases = {
      # the low stage runs at the minimum airflow (420 cfm/ton); nothing else changes
      [350.0, 0.40] => { 1 => [0.40, 0.333], 2 => [0.666, 0.666], 3 => [1.0, 1.0] },
      # the low stage at the minimum airflow would be at 480 cfm/ton: capacity raised to 450 cfm/ton
      [400.0, 0.40] => { 1 => [0.40, 0.40 * 400.0 / 450.0], 2 => [0.666, 0.666], 3 => [1.0, 1.0] },
      # minimum outdoor air of 0.65: low stage capacity raised, medium stage untouched
      [300.0, 0.65] => { 1 => [0.65, 0.65 * 300.0 / 450.0], 2 => [0.666, 0.666], 3 => [1.0, 1.0] },
      # minimum outdoor air of 0.90: the low stage would need 0.70 of the rated capacity and is removed; the medium
      # stage runs at the minimum airflow with its capacity raised to 450 cfm/ton
      [350.0, 0.90] => { 2 => [0.90, 0.90 * 350.0 / 450.0], 3 => [1.0, 1.0] },
      # all outdoor air: the medium stage takes the full allowance and stays above 450 cfm/ton
      [400.0, 1.0] => { 2 => [1.0, 0.666 + (0.334 * 0.65)], 3 => [1.0, 1.0] },
      # rated airflow below 300 cfm/ton: the medium stage's airflow is raised to 300 cfm/ton
      [250.0, 0.40] => { 1 => [0.40, 0.333], 2 => [0.666 * 300.0 / 250.0, 0.666], 3 => [1.0, 1.0] },
      # rated airflow above 450 cfm/ton: the medium stage's airflow is lowered to 450 cfm/ton, the low stage's
      # capacity is raised
      [500.0, 0.40] => { 1 => [0.40, 0.40 * 500.0 / 450.0], 2 => [0.666 * 450.0 / 500.0, 0.666], 3 => [1.0, 1.0] }
    }
    cases.each do |(rated_cfm_per_ton, min_ratio), expected|
      label = "#{rated_cfm_per_ton.round(0)} cfm/ton, minimum airflow #{min_ratio}"
      airflow = rated_cfm_per_ton * m_3_per_s_per_w_per_cfm_per_ton * capacity_w
      flows, caps = measure.cooling_stage_flows_and_capacities(capacity_w, airflow, min_ratio * airflow)
      puts("--- DEBUGGING: #{label}: flows #{flows.transform_values { |v| (v / airflow).round(4) }} caps #{caps.transform_values { |v| (v / capacity_w).round(4) }}")
      assert_equal(expected.keys.sort, caps.keys.sort, "#{label}: stages kept")
      assert_equal(caps.keys.sort, flows.keys.sort, "#{label}: airflow and capacity stages differ")
      expected.each do |stage, (flow_fraction, cap_fraction)|
        assert_in_delta(flow_fraction, flows[stage] / airflow, 1e-4, "#{label}: stage #{stage} airflow fraction")
        assert_in_delta(cap_fraction, caps[stage] / capacity_w, 1e-4, "#{label}: stage #{stage} capacity fraction")
        assert(flows[stage] >= (min_ratio * airflow) - 1e-9, "#{label}: stage #{stage} airflow is below the minimum airflow")
      end
      caps.keys.sort.each_cons(2) do |lower, higher|
        assert(flows[higher] >= flows[lower] - 1e-9, "#{label}: stage #{higher} moves less air than stage #{lower}")
        assert(caps[higher] > caps[lower], "#{label}: stage #{higher} has no more capacity than stage #{lower}")
      end
    end
  end

  def test_get_reference_cop_ratio
    puts('### DEBUGGING: test_get_reference_cop_ratio')

    # test: zero input
    stage_number = 0
    cop_ratio = UpgradeHvacRtuAdv.get_reference_cop_ratio(@runner, stage_number)
    puts("--- DEBUGGING: cop_ratio = #{cop_ratio}")
    assert_nil(cop_ratio)

    # test: 1
    stage_number = 1
    cop_ratio = UpgradeHvacRtuAdv.get_reference_cop_ratio(@runner, stage_number)
    puts("--- DEBUGGING: cop_ratio = #{cop_ratio}")
    assert_in_epsilon(1.130014, cop_ratio, 0.001)

    # test: 2
    stage_number = 2
    cop_ratio = UpgradeHvacRtuAdv.get_reference_cop_ratio(@runner, stage_number)
    puts("--- DEBUGGING: cop_ratio = #{cop_ratio}")
    assert_in_epsilon(1.096739, cop_ratio, 0.001)

    # test: 3
    stage_number = 3
    cop_ratio = UpgradeHvacRtuAdv.get_reference_cop_ratio(@runner, stage_number)
    puts("--- DEBUGGING: cop_ratio = #{cop_ratio}")
    assert_in_epsilon(1.0, cop_ratio, 0.001)

    # test: 4
    stage_number = 4
    cop_ratio = UpgradeHvacRtuAdv.get_reference_cop_ratio(@runner, stage_number)
    puts("--- DEBUGGING: cop_ratio = #{cop_ratio}")
    assert_nil(cop_ratio)
  end

  def test_get_rated_cfm_per_ton
    puts('### DEBUGGING: test_get_rated_cfm_per_ton')

    # test: zero input
    rated_capacity_w = 0
    cfm_per_ton = UpgradeHvacRtuAdv.get_rated_cfm_per_ton(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cfm_per_ton = #{cfm_per_ton}")
    assert_nil(cfm_per_ton)

    # test: very small
    rated_capacity_w = 1
    cfm_per_ton = UpgradeHvacRtuAdv.get_rated_cfm_per_ton(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cfm_per_ton = #{cfm_per_ton}")
    assert_in_epsilon(400, cfm_per_ton, 0.001)

    # test: small unit
    rated_capacity_w = 30000
    cfm_per_ton = UpgradeHvacRtuAdv.get_rated_cfm_per_ton(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cfm_per_ton = #{cfm_per_ton}")
    assert_in_epsilon(365.844, cfm_per_ton, 0.001)

    # test: medium unit
    rated_capacity_w = 50000
    cfm_per_ton = UpgradeHvacRtuAdv.get_rated_cfm_per_ton(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cfm_per_ton = #{cfm_per_ton}")
    assert_in_epsilon(354.9288, cfm_per_ton, 0.001)

    # test: large unit
    rated_capacity_w = 1000000
    cfm_per_ton = UpgradeHvacRtuAdv.get_rated_cfm_per_ton(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cfm_per_ton = #{cfm_per_ton}")
    assert_in_epsilon(324, cfm_per_ton, 0.001)
  end

  def test_get_rated_cop_cooling_adv
    puts('### DEBUGGING: test_get_rated_cop_cooling_adv')

    # test: zero input
    rated_capacity_w = 0
    cop = UpgradeHvacRtuAdv.get_rated_cop_cooling_adv(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cop = #{cop}")
    assert_nil(cop)

    # test: very small
    rated_capacity_w = 0.001
    cop = UpgradeHvacRtuAdv.get_rated_cop_cooling_adv(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cop = #{cop}")
    assert_in_epsilon(4.26, cop, 0.001)

    # test: small unit
    rated_capacity_w = 30000
    cop = UpgradeHvacRtuAdv.get_rated_cop_cooling_adv(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cop = #{cop}")
    assert_in_epsilon(4.177824, cop, 0.001)

    # test: medium unit
    rated_capacity_w = 50000
    cop = UpgradeHvacRtuAdv.get_rated_cop_cooling_adv(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cop = #{cop}")
    assert_in_epsilon(3.95019, cop, 0.001)

    # test: large unit
    rated_capacity_w = 1000000
    cop = UpgradeHvacRtuAdv.get_rated_cop_cooling_adv(@runner, rated_capacity_w)
    puts("--- DEBUGGING: cop = #{cop}")
    assert_in_epsilon(3.62, cop, 0.001)
  end

  def load_model(osm_path)
    translator = OpenStudio::OSVersion::VersionTranslator.new
    model = translator.loadModel(OpenStudio::Path.new(osm_path))
    assert(!model.empty?)
    model.get
  end

  def run_dir(test_name)
    # always generate test output in specially named 'output' directory so
    # result files are not made part of the measure
    "#{File.dirname(__FILE__)}/output/#{test_name}"
  end

  def model_input_path(osm_name)
    File.join(File.dirname(__FILE__), "../../../tests/models/#{osm_name}")
  end

  def epw_input_path(epw_name)
    File.join(File.dirname(__FILE__), "../../../tests/weather/#{epw_name}")
  end

  def model_output_path(test_name)
    "#{run_dir(test_name)}/#{test_name}.osm"
  end

  def sql_path(test_name)
    "#{run_dir(test_name)}/run/eplusout.sql"
  end

  def report_path(test_name)
    "#{run_dir(test_name)}/reports/eplustbl.html"
  end

  # applies the measure and then runs the model
  def set_weather_and_apply_measure_and_run(
    test_name,
    measure,
    argument_map,
    osm_path,
    epw_path,
    run_model: false,
    model: nil,
    apply: true,
    expected_results: 'Success'
  )
    assert(File.exist?(osm_path))
    assert(File.exist?(epw_path))
    ddy_path = "#{epw_path.gsub('.epw', '')}.ddy"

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

    # load the test model
    model = load_model(new_osm_path) if model.nil?

    # set model weather file
    epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(new_epw_path))
    OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
    assert(model.weatherFile.is_initialized)

    # set design days
    if File.exist?(ddy_path)

      # remove all the Design Day objects that are in the file
      model.getObjectsByType('OS:SizingPeriod:DesignDay'.to_IddObjectType).each(&:remove)

      # load ddy
      ddy_model = OpenStudio::EnergyPlus.loadAndTranslateIdf(ddy_path).get

      ddy_model.getDesignDays.sort.each do |d|
        # grab only the ones that matter
        ddy_list = [
          # Annual heating 99.6%
          /Htg 99.6. Condns DB/,
          # Annual humidity (for cooling towers and evap coolers)
          /Clg .4. Condns WB=>MDB/,
          # Annual cooling
          /Clg .4. Condns DB=>MWB/,
          # Monthly cooling DB=>MCWB (to handle solar-gain-driven cooling)
          /August .4. Condns DB=>MCWB/,
          /September .4. Condns DB=>MCWB/,
          /October .4. Condns DB=>MCWB/
        ]
        ddy_list.each do |ddy_name_regex|
          if d.name.get.to_s.match?(ddy_name_regex)
            @runner.registerInfo("Adding object #{d.name}")

            # add the object to the existing model
            model.addObject(d.clone)
            break
          end
        end
      end

      # assert
      assert_equal(false, model.getDesignDays.empty?)
    end

    if apply
      # run the measure
      puts "\nAPPLYING MEASURE..."
      measure.run(model, @runner, argument_map)
      result = @runner.result
      result_success = result.value.valueName == 'Success'
      assert_equal(expected_results, result.value.valueName)

      # Show the output
      show_output(result)
    end

    # adding output variables (for debugging)
    out_vars = [
      'Air System Mixed Air Mass Flow Rate',
      'Fan Air Mass Flow Rate',
      'Fan Electricity Rate',
      'Unitary System Predicted Sensible Load to Setpoint Heat Transfer Rate',
      'Cooling Coil Total Cooling Rate',
      'Cooling Coil Electricity Rate',
      'Cooling Coil Runtime Fraction',
      'Cooling Coil Upper Speed Level ',
      'Cooling Coil Neighboring Speed Levels Ratio',
      'Heating Coil Heating Rate',
      'Heating Coil Electricity Rate',
      'Heating Coil Runtime Fraction',
      'Unitary System DX Coil Cycling Ratio',
      'Unitary System DX Coil Speed Ratio',
      'Unitary System DX Coil Speed Level',
      'Unitary System Total Cooling Rate',
      'Unitary System Total Heating Rate',
      'Unitary System Electricity Rate',
      'HVAC System Solver Iteration Count',
      'Site Outdoor Air Drybulb Temperature',
      'Heating Coil Crankcase Heater Electricity Rate',
      'Heating Coil Defrost Electricity Rate',
      'System Node Temperature',
      'System Node Mass Flow Rate'
    ]
    out_vars.each do |out_var_name|
      ov = OpenStudio::Model::OutputVariable.new('ov', model)
      ov.setKeyValue('*')
      ov.setReportingFrequency('TimeStep')
      ov.setVariableName(out_var_name)
    end
    model.getOutputControlFiles.setOutputCSV(true)

    if run_model
      puts "\nRUNNING MODEL..."

      std = Standard.build('90.1-2013')
      std.model_run_simulation_and_log_errors(model, run_dir(test_name))

      # Check that the model ran successfully
      assert(File.exist?(sql_path(test_name)))
    end

    # Save model
    model.applySizingValues
    model.save(model_output_path(test_name), true)

    # change back directory
    Dir.chdir(start_dir)

    result
  end

  def test_number_of_arguments_and_argument_names
    # This test ensures that the current test is matched to the measure inputs
    test_name = 'test_number_of_arguments_and_argument_names'
    puts "\n######\nTEST:#{test_name}\n######\n"

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Make an empty model
    model = OpenStudio::Model::Model.new

    # Get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(3, arguments.size)
    assert_equal('hr', arguments[0].name)
    assert_equal('dcv', arguments[1].name)
    assert_equal('debug_verbose', arguments[2].name)
  end

  def data_point_ordering_check(lookup_table_in_hash)
    tables = lookup_table_in_hash[:tables][:curves][:table]

    tables.each do |table|
      next unless table[:form] == 'MultiVariableLookupTable'

      puts("--- checking table format: #{table[:name]}")

      # Extract and sort data_point keys numerically
      points = table.select { |k, _| k.to_s.match?(/^data_point\d+$/) }
                    .sort_by { |k, _| k.to_s.match(/\d+/)[0].to_i }
                    .map { |_, v| v.split(',').first(2).map(&:to_f) }

      # Now check if x2 varies first (should see repeated x1s for several rows)
      x1s, x2s = points.transpose

      # Build pairs and check how they vary
      last_x1, last_x2 = points[0]
      x1_first_changes = 0
      x2_first_changes = 0

      points.each_cons(2) do |(x1a, x2a), (x1b, x2b)|
        if x1a != x1b && x2a == x2b
          x1_first_changes += 1
        elsif x1a == x1b && x2a != x2b
          x2_first_changes += 1
        end
      end

      # If x1 changes more frequently while x2 is stable, the ordering is wrong
      assert(x2_first_changes >= x1_first_changes,
             'Invalid data point order: x1 varies before x2 in some cases')
    end
  end

  def test_table_lookup_format
    # This test ensures the format of lookup tables
    test_name = 'test_lookup_table_format'
    puts "\n######\nTEST:#{test_name}\n######\n"

    path_to_jsons = "#{__dir__}/../resources/*.json"
    json_files = Dir.glob(path_to_jsons)
    json_files.each do |file_path|
      content = File.read(file_path)
      hash = JSON.parse(content, symbolize_names: true)
      puts("### checking json file: #{file_path}")

      # Now `hash` is your Ruby hash from JSON
      # You can insert your test logic here
      assert(hash[:tables], "Missing :tables key in #{file_path}")

      # check lookup table format
      data_point_ordering_check(hash)
    rescue JSON::ParserError => e
      flunk "JSON parsing failed for #{file_path}: #{e.message}"
    end
  end

  def _mimic_hardsize_model(model, test_dir)
    standard = Standard.build('ComStock DOE Ref Pre-1980')

    # Run a sizing run to determine equipment capacities and flow rates
    if standard.model_run_sizing_run(model, test_dir.to_s) == false
      puts('Sizing run for Hardsize model failed, cannot hard-size model.')
      return false
    end

    # APPLY
    model.applySizingValues

    # TODO: remove once this functionality is added to
    # the OpenStudio C++ for hard sizing UnitarySystems
    model.getAirLoopHVACUnitarySystems.each do |unitary|
      if model.version < OpenStudio::VersionString.new('3.7.0')
        unitary.setSupplyAirFlowRateMethodDuringCoolingOperation('SupplyAirFlowRate')
        unitary.setSupplyAirFlowRateMethodDuringHeatingOperation('SupplyAirFlowRate')
      end
    end
    # TODO: remove once this functionality is added to
    # the OpenStudio C++ for hard sizing Sizing:System
    model.getSizingSystems.each do |sizing_system|
      next if sizing_system.isDesignOutdoorAirFlowRateAutosized

      sizing_system.setSystemOutdoorAirMethod('ZoneSum')
    end

    return model
  end

  # unitary systems this measure created; kitchens and data centers keep their original unit
  def adv_rtus(model)
    model.getAirLoopHVACUnitarySystems.sort.select { |us| us.name.to_s.include?('RTU SZ-VAV high-efficiency') }
  end

  # value of an OpenStudio optional, or nil when it is not set
  def optional_value(value)
    return value if value.is_a?(Numeric)

    value.is_initialized ? value.get : nil
  end

  # assert every advanced RTU's terminal passes at least the minimum outdoor air (OA) flow whenever the fan runs:
  # the terminal's maximum airflow is hard-sized to the loop design airflow, and its minimum airflow (zone minimum air
  # flow fraction x maximum) is at least the minimum OA flow and equals the unit's no-load airflow.
  # A terminal that asks for less air than the fan moves can leave the OA controller with no airflow, which closes
  # the outdoor air while the fan runs: see assert_oa_controller_sees_fan_airflow.
  # Call this on the model as the measure left it; a later sizing run hard-sizes the terminal maximum on its own.
  def assert_terminal_minimum_is_no_load_airflow(model, label)
    rtus = adv_rtus(model)
    refute_empty(rtus, "#{label}: no advanced RTUs to check")

    rtus.each do |us|
      air_loop_hvac = us.airLoopHVAC.get
      name = "#{label} #{air_loop_hvac.name}"
      controller_oa = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
      oa = optional_value(controller_oa.minimumOutdoorAirFlowRate) || optional_value(controller_oa.autosizedMinimumOutdoorAirFlowRate)
      design = optional_value(air_loop_hvac.designSupplyAirFlowRate) || optional_value(air_loop_hvac.autosizedDesignSupplyAirFlowRate)
      no_load = optional_value(us.supplyAirFlowRateWhenNoCoolingorHeatingisRequired)
      refute_nil(oa, "#{name}: no minimum OA flow")
      refute_nil(design, "#{name}: no design supply airflow")
      refute_nil(no_load, "#{name}: no no-load supply airflow")

      terminal = air_loop_hvac.demandComponents.map(&:to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat).find(&:is_initialized)
      refute_nil(terminal, "#{name}: no VAV heat and cool terminal on the air loop")
      terminal_max = optional_value(terminal.get.maximumAirFlowRate)
      refute_nil(terminal_max, "#{name}: the terminal's maximum airflow is not hard-sized")
      assert_in_delta(design, terminal_max, design * 1e-6,
                      "#{name}: terminal maximum airflow #{terminal_max.round(4)} m3/s differs from the loop design airflow #{design.round(4)} m3/s")
      terminal_min = terminal.get.zoneMinimumAirFlowFraction * terminal_max
      assert(terminal_min >= oa * (1 - 1e-6),
             "#{name}: terminal minimum airflow #{terminal_min.round(4)} m3/s is below the minimum OA flow #{oa.round(4)} m3/s")
      assert_in_delta(no_load, terminal_min, no_load * 1e-6,
                      "#{name}: terminal minimum airflow #{terminal_min.round(4)} m3/s differs from the no-load airflow #{no_load.round(4)} m3/s")
    end
  end

  # assert the outdoor air controller of every advanced RTU air loop saw airflow whenever the supply fan ran, from the
  # Fan Air Mass Flow Rate and Air System Mixed Air Mass Flow Rate records of an annual run.
  # With a terminal minimum of 0 the terminal asks for no air while its zone has no load. In a model with no zone
  # exhaust fan, EnergyPlus then reports no mixed air flow and delivers no outdoor air in those timesteps, although
  # the fan runs at its no-load airflow. A model used with this check must not have a zone exhaust fan, or the check
  # passes whatever the terminal minimum is.
  def assert_oa_controller_sees_fan_airflow(model, test_name)
    sql = OpenStudio::SqlFile.new(OpenStudio::Path.new(sql_path(test_name)))
    series = lambda do |variable, key|
      'SELECT r.TimeIndex AS ti, r.Value AS v FROM ReportData r ' \
        'JOIN ReportDataDictionary d ON d.ReportDataDictionaryIndex = r.ReportDataDictionaryIndex ' \
        'JOIN Time t ON t.TimeIndex = r.TimeIndex ' \
        "WHERE d.Name = '#{variable}' AND d.KeyValue = '#{key.upcase.gsub("'", "''")}' AND t.WarmupFlag = 0 " \
        'AND t.EnvironmentPeriodIndex IN (SELECT EnvironmentPeriodIndex FROM EnvironmentPeriods WHERE EnvironmentType = 3)'
    end
    rtus = adv_rtus(model)
    refute_empty(rtus, "#{test_name}: no advanced RTUs to check")

    rtus.each do |us|
      air_loop_hvac = us.airLoopHVAC.get
      fan = series.call('Fan Air Mass Flow Rate', us.supplyFan.get.name.to_s)
      mixed = series.call('Air System Mixed Air Mass Flow Rate', air_loop_hvac.name.to_s)
      joined = "FROM (#{fan}) f JOIN (#{mixed}) m ON m.ti = f.ti"
      fan_records = sql.execAndReturnFirstInt("SELECT COUNT(*) #{joined} WHERE f.v > 0").get
      assert(fan_records.positive?, "#{test_name} #{air_loop_hvac.name}: no records with the supply fan running in the sql")

      # records where the controller saw no airflow while the fan ran, and the year's mixed air over the year's fan
      # airflow. The two flows need not match record by record: the terminal can sit at its minimum while the unit's
      # fan runs at a higher airflow, and the terminal minimum still carries the minimum outdoor air.
      no_air_records = sql.execAndReturnFirstInt("SELECT COUNT(*) #{joined} WHERE f.v > 0 AND m.v < 0.01 * f.v").get
      ratio = sql.execAndReturnFirstDouble("SELECT SUM(m.v) / SUM(f.v) #{joined}").get
      assert_equal(0, no_air_records,
                   "#{test_name} #{air_loop_hvac.name}: the outdoor air controller saw no airflow in #{no_air_records} of #{fan_records} records with the fan running")
      assert(ratio >= 0.9, "#{test_name} #{air_loop_hvac.name}: annual mixed air flow is #{ratio.round(3)} of the fan's airflow")
    end
  ensure
    sql&.close
  end

  # assert every advanced RTU has a UnitarySystemPerformance:Multispeed object whose no-load ratio gives the unit's
  # no-load airflow: EnergyPlus takes the no-load airflow of a unit with a multispeed coil as that ratio times the
  # cooling supply airflow and ignores the unit's own no-load airflow. Without the object OpenStudio writes one with a
  # blank ratio (EnergyPlus default 1), and the fan runs at full airflow whenever there is no load.
  # The stage ratios must be each cooling stage's rated airflow over the cooling supply airflow.
  # The cooling coil must be a multispeed coil: OpenStudio 3.10 writes an assigned performance object with one cooling
  # speed for a variable-speed coil, which stops EnergyPlus (the annual test would catch that).
  def assert_no_load_airflow_ratio(model, label)
    rtus = adv_rtus(model)
    refute_empty(rtus, "#{label}: no advanced RTUs to check")

    rtus.each do |us|
      name = "#{label} #{us.name}"
      no_load = optional_value(us.supplyAirFlowRateWhenNoCoolingorHeatingisRequired)
      clg_flow = optional_value(us.supplyAirFlowRateDuringCoolingOperation)
      refute_nil(no_load, "#{name}: no no-load supply airflow")
      refute_nil(clg_flow, "#{name}: no cooling supply airflow")
      assert(us.designSpecificationMultispeedObject.is_initialized, "#{name}: no multispeed performance object assigned")
      performance = us.designSpecificationMultispeedObject.get

      ratio = performance.noLoadSupplyAirflowRateRatio
      assert_in_delta(no_load, ratio * clg_flow, no_load * 1e-6,
                      "#{name}: no-load ratio #{ratio.round(4)} x cooling airflow #{clg_flow.round(4)} m3/s differs from the no-load airflow #{no_load.round(4)} m3/s")
      assert(ratio >= 0.40 - 1e-6, "#{name}: no-load ratio #{ratio.round(4)} is below the 0.40 minimum airflow")
      assert(ratio <= 1.0 + 1e-6, "#{name}: no-load ratio #{ratio.round(4)} exceeds 1.0")

      assert(us.coolingCoil.get.to_CoilCoolingDXMultiSpeed.is_initialized, "#{name}: the cooling coil is not a multispeed coil")
      stages = us.coolingCoil.get.to_CoilCoolingDXMultiSpeed.get.stages
      fields = performance.supplyAirflowRatioFields
      assert_equal(stages.size, fields.size, "#{name}: one airflow ratio field per cooling stage expected")
      stages.each_with_index do |stage, i|
        assert_in_delta(stage.ratedAirFlowRate.get / clg_flow, optional_value(fields[i].coolingRatio), 1e-6,
                        "#{name}: cooling stage #{i + 1} airflow ratio differs from its rated airflow over the cooling airflow")
        assert_in_delta(1.0, optional_value(fields[i].heatingRatio), 1e-6, "#{name}: heating airflow ratio #{i + 1} is not 1.0")
      end
    end
  end

  # assert every advanced RTU's supply fan sits at the no-load airflow while its zone has no load, from the records of
  # an annual run where the unit's predicted sensible load is zero and the fan runs. The measure is the mean fan
  # airflow in those records over the unit's design airflow, against the measure's minimum airflow ratio.
  # - The ratio is read from the fan's power minimum flow fraction: a model saved after a simulation carries the
  #   no-load airflow EnergyPlus used, not the one the measure set.
  # - The design airflow is turned into a mass flow with EnergyPlus' standard air density for the site elevation (dry
  #   air at 20 C and the standard pressure at that elevation). The year's highest fan airflow is no reference: a unit
  #   that idles at its minimum may never reach its design airflow.
  # Before the no-load ratio was set the fan ran at the design airflow in these records.
  def assert_fan_at_no_load_airflow_without_load(model, test_name)
    sql = OpenStudio::SqlFile.new(OpenStudio::Path.new(sql_path(test_name)))
    series = lambda do |variable, key|
      'SELECT r.TimeIndex AS ti, r.Value AS v FROM ReportData r ' \
        'JOIN ReportDataDictionary d ON d.ReportDataDictionaryIndex = r.ReportDataDictionaryIndex ' \
        'JOIN Time t ON t.TimeIndex = r.TimeIndex ' \
        "WHERE d.Name = '#{variable}' AND d.KeyValue = '#{key.upcase.gsub("'", "''")}' AND t.WarmupFlag = 0 " \
        'AND t.EnvironmentPeriodIndex IN (SELECT EnvironmentPeriodIndex FROM EnvironmentPeriods WHERE EnvironmentType = 3)'
    end
    rtus = adv_rtus(model)
    refute_empty(rtus, "#{test_name}: no advanced RTUs to check")
    assert(model.weatherFile.is_initialized, "#{test_name}: the model has no weather file to take the site elevation from")
    standard_pressure_pa = 101_325.0 * ((1.0 - (2.25577e-5 * model.weatherFile.get.elevation))**5.2559)
    standard_density_kg_per_m3 = standard_pressure_pa / (287.0 * 293.15)

    rtus.each do |us|
      name = "#{test_name} #{us.name}"
      fan = series.call('Fan Air Mass Flow Rate', us.supplyFan.get.name.to_s)
      load = series.call('Unitary System Predicted Sensible Load to Setpoint Heat Transfer Rate', us.name.to_s)
      joined = "FROM (#{fan}) f JOIN (#{load}) q ON q.ti = f.ti"
      no_load_records = sql.execAndReturnFirstInt("SELECT COUNT(*) #{joined} WHERE f.v > 0 AND q.v = 0").get
      assert(no_load_records > 100, "#{name}: only #{no_load_records} records with the fan running and no load; the check needs a model that idles")

      mean_no_load_kg_per_s = sql.execAndReturnFirstDouble("SELECT AVG(f.v) #{joined} WHERE f.v > 0 AND q.v = 0").get
      design_m3_per_s = [optional_value(us.supplyAirFlowRateDuringCoolingOperation), optional_value(us.supplyAirFlowRateDuringHeatingOperation)].max
      actual = mean_no_load_kg_per_s / (design_m3_per_s * standard_density_kg_per_m3)
      expected = optional_value(us.supplyFan.get.to_FanVariableVolume.get.fanPowerMinimumFlowFraction)
      assert_in_delta(expected, actual, 0.03,
                      "#{name}: with no load the fan averages #{actual.round(3)} of the design airflow, expected #{expected.round(3)}")
    end
  ensure
    sql&.close
  end

  # assert every advanced RTU's supply fan moves at least the unit's minimum airflow in the records of an annual run
  # where the unit is above its lowest cooling stage. The compressor then runs the whole record, so the fan's airflow
  # is a blend of two stage airflows whatever the fan mode. Before the stage airflows were raised to the unit's
  # minimum, the lowest stage ran at a third of the design airflow: a unit just above it moved less than its minimum
  # airflow and, with a high outdoor air share, less than its minimum outdoor air.
  # The minimum airflow ratio and the design mass flow are taken as in assert_fan_at_no_load_airflow_without_load.
  def assert_fan_at_least_minimum_airflow_while_cooling(model, test_name)
    sql = OpenStudio::SqlFile.new(OpenStudio::Path.new(sql_path(test_name)))
    series = lambda do |variable, key|
      'SELECT r.TimeIndex AS ti, r.Value AS v FROM ReportData r ' \
        'JOIN ReportDataDictionary d ON d.ReportDataDictionaryIndex = r.ReportDataDictionaryIndex ' \
        'JOIN Time t ON t.TimeIndex = r.TimeIndex ' \
        "WHERE d.Name = '#{variable}' AND d.KeyValue = '#{key.upcase.gsub("'", "''")}' AND t.WarmupFlag = 0 " \
        'AND t.EnvironmentPeriodIndex IN (SELECT EnvironmentPeriodIndex FROM EnvironmentPeriods WHERE EnvironmentType = 3)'
    end
    rtus = adv_rtus(model)
    refute_empty(rtus, "#{test_name}: no advanced RTUs to check")
    assert(model.weatherFile.is_initialized, "#{test_name}: the model has no weather file to take the site elevation from")
    standard_pressure_pa = 101_325.0 * ((1.0 - (2.25577e-5 * model.weatherFile.get.elevation))**5.2559)
    standard_density_kg_per_m3 = standard_pressure_pa / (287.0 * 293.15)

    rtus.each do |us|
      name = "#{test_name} #{us.name}"
      fan = series.call('Fan Air Mass Flow Rate', us.supplyFan.get.name.to_s)
      speed = series.call('Unitary System DX Coil Speed Level', us.name.to_s)
      joined = "FROM (#{fan}) f JOIN (#{speed}) s ON s.ti = f.ti"
      staged_records = sql.execAndReturnFirstInt("SELECT COUNT(*) #{joined} WHERE s.v >= 2").get
      assert(staged_records > 20, "#{name}: only #{staged_records} records above the lowest cooling stage; the check needs a model that cools")

      lowest_kg_per_s = sql.execAndReturnFirstDouble("SELECT MIN(f.v) #{joined} WHERE s.v >= 2").get
      design_m3_per_s = [optional_value(us.supplyAirFlowRateDuringCoolingOperation), optional_value(us.supplyAirFlowRateDuringHeatingOperation)].max
      actual = lowest_kg_per_s / (design_m3_per_s * standard_density_kg_per_m3)
      expected = optional_value(us.supplyFan.get.to_FanVariableVolume.get.fanPowerMinimumFlowFraction)
      assert(actual >= expected - 0.03,
             "#{name}: above the lowest cooling stage the fan moved as little as #{actual.round(3)} of the design airflow (lowest of #{staged_records} records), below the minimum of #{expected.round(3)}")
    end
  ensure
    sql&.close
  end

  def verify_adv_rtu(test_name, measure, argument_map, osm_path, epw_path)
    # set weather file but not apply measure
    result = set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path,
                                                   epw_path, run_model: false, apply: false)
    model = load_model(model_output_path(test_name))

    # hardsize model
    model = _mimic_hardsize_model(model, "#{run_dir(test_name)}/SR_before")

    # get initial gas heating coils
    li_gas_htg_coils_initial = model.getCoilHeatingGass

    # get initial number of applicable air loops
    li_unitary_sys_initial = model.getAirLoopHVACUnitarySystems

    # get initial unitary system schedules for outdoor air and general operation
    # these will be compared against applied HP-RTU system
    dict_oa_sched_min_initial = {}
    dict_min_oa_initial = {}
    model.getAirLoopHVACs.sort.each do |air_loop_hvac|
      # get thermal zone for dictionary mapping
      thermal_zone = air_loop_hvac.thermalZones[0]

      # get OA schedule from OA controller
      oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem.get
      controller_oa = oa_system.getControllerOutdoorAir
      oa_schedule = controller_oa.minimumOutdoorAirSchedule.get
      dict_oa_sched_min_initial[thermal_zone.name.to_s] = oa_schedule

      # get min/max outdoor air flow rate
      min_oa = controller_oa.minimumOutdoorAirFlowRate.get
      max_oa = controller_oa.maximumOutdoorAirFlowRate.get
      dict_min_oa_initial[thermal_zone.name.to_s] = min_oa
    end

    # set weather file and apply measure
    result = set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path,
                                                   epw_path, run_model: false, apply: true)
    model = load_model(model_output_path(test_name))

    # the new terminals carry the unit's minimum airflow; checked before the sizing run below hard-sizes them
    assert_terminal_minimum_is_no_load_airflow(model, test_name)
    assert_no_load_airflow_ratio(model, test_name)
    # the cooling stages as the measure set them: applying the sizing run's values below replaces each stage's
    # airflow and capacity with EnergyPlus' own design sizes (equal steps of the highest stage)
    adv_rtus(model).each { |us| assert_cooling_stages_respect_minimum_airflow(us) }

    # hardsize model
    model = _mimic_hardsize_model(model, "#{run_dir(test_name)}/SR_after")

    # get list of final unitary systems
    li_unitary_sys_final = model.getAirLoopHVACUnitarySystems

    # assert same number of unitary systems as initial
    assert_equal(li_unitary_sys_initial.size, li_unitary_sys_final.size)

    # get final unitary system schedules for outdoor air and general operation
    # these will be compared against original system
    dict_oa_sched_min_final = {}
    dict_min_oa_final = {}
    dict_max_oa_final = {}
    model.getAirLoopHVACs.sort.each do |air_loop_hvac|
      # get thermal zone for dictionary mapping
      thermal_zone = air_loop_hvac.thermalZones[0]

      # get OA schedule from OA controller
      oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem.get
      controller_oa = oa_system.getControllerOutdoorAir
      oa_schedule = controller_oa.minimumOutdoorAirSchedule.get
      dict_oa_sched_min_final[thermal_zone.name.to_s] = oa_schedule

      # get min/max outdoor air flow rate
      min_oa = controller_oa.minimumOutdoorAirFlowRate.get
      max_oa = controller_oa.maximumOutdoorAirFlowRate.get
      dict_min_oa_final[thermal_zone.name.to_s] = min_oa
    end

    # assert outdoor air values match between initial and new system
    model.getThermalZones.sort.each do |thermal_zone|
      assert_equal(dict_oa_sched_min_initial[thermal_zone.name.to_s],
                   dict_oa_sched_min_final[thermal_zone.name.to_s])
      assert_in_epsilon(dict_min_oa_initial[thermal_zone.name.to_s].to_f,
                        dict_min_oa_final[thermal_zone.name.to_s].to_f, 0.001)
    end

    # assert characteristics of new unitary systems
    li_unitary_sys_final.sort.each do |system|
      puts("### CHECKING: airloophvacunitarysystem = #{system.name}")

      # skip for inapplicable (not upgraded) RTUs
      if system.name.to_s.downcase.include?('kitchen')
        puts('--- CHECKING: skipping for this RTU which was not'\
             ' upgraded due to space type (i.e., kitchen)')
        next
      end

      # skip for inapplicable (not upgraded) RTUs
      if system.name.to_s.downcase.include?('datacenter') ||
         system.name.to_s.downcase.include?('data center')
        puts('--- CHECKING: skipping for this RTU which was'\
             ' not upgraded due to space type (i.e., data center)')
        next
      end

      # assert new unitary systems all have variable speed fans
      puts('--- CHECKING: Expected supply fan to be variable volume')
      fan = system.supplyFan.get
      assert(fan.to_FanVariableVolume.is_initialized,
             'Expected supply fan to be variable volume')

      # assert supplemental heating coil availability
      puts('--- CHECKING: Expected supplemental heating coil to be available')
      sup_htg_coil_elec = system.supplementalHeatingCoil.get
      sup_htg_coil_elec_avail = sup_htg_coil_elec.to_CoilHeatingElectric.is_initialized
      sup_htg_coil_gas = system.supplementalHeatingCoil.get
      sup_htg_coil_gas_avail = sup_htg_coil_gas.to_CoilHeatingGas.is_initialized
      sup_htg_coil_avail = sup_htg_coil_elec_avail || sup_htg_coil_gas_avail
      assert(sup_htg_coil_avail, 'Expected supplemental heating coil to be available')

      # ***cooling***
      # assert new unitary systems all have multispeed DX cooling coils
      puts('--- CHECKING: Expected cooling coil to be multispeed')
      clg_coil = system.coolingCoil.get
      assert(clg_coil.to_CoilCoolingDXMultiSpeed.is_initialized,
             'Expected cooling coil to be multispeed')
      clg_coil = clg_coil.to_CoilCoolingDXMultiSpeed.get

      # assert multispeed cooling coil has 3 stages, or 2 where the unit's minimum airflow removes the low stage
      puts('--- CHECKING: Expected cooling coil to have 2 or 3 stages')
      stages = clg_coil.stages
      assert_includes([2, 3], stages.size, 'Expected cooling coil to have 2 or 3 stages')

      # assert the highest stage's flowrate matches design flow rate
      puts('--- CHECKING: Expected the highest stage flowrate to match design flow rate')
      clg_dsn_flowrate = system.supplyAirFlowRateDuringCoolingOperation
      assert_in_delta(clg_dsn_flowrate.to_f, stages.last.ratedAirFlowRate.get, 0.000001,
                      'Expected the highest stage flowrate to match design flow rate')
    end
    result
  end

  # assert an advanced RTU's cooling stages: no stage moves less air than the unit's minimum airflow (the lowest
  # stage ran at a third of the design airflow before, below the minimum outdoor air of units with a high outdoor air
  # share), airflow does not rise and capacity falls toward the lower stages, each stage's rated sensible heat ratio
  # follows its airflow per capacity, and a lower stage is outside 300 to 450 cfm/ton only where the medium stage has
  # taken its full capacity allowance (65% of the step to the high stage) and the unit's minimum airflow still holds
  # it above the limit. The high stage keeps the airflow per capacity of the coil it replaces.
  # The unit's minimum airflow is read as the fan's power minimum flow fraction times the cooling supply airflow.
  def assert_cooling_stages_respect_minimum_airflow(system)
    stages = system.coolingCoil.get.to_CoilCoolingDXMultiSpeed.get.stages
    clg_flow = optional_value(system.supplyAirFlowRateDuringCoolingOperation)
    min_ratio = optional_value(system.supplyFan.get.to_FanVariableVolume.get.fanPowerMinimumFlowFraction)
    refute_nil(clg_flow, "#{system.name}: no cooling supply airflow")
    refute_nil(min_ratio, "#{system.name}: no fan power minimum flow fraction")
    min_airflow = min_ratio * clg_flow

    stages.each_with_index do |stage, i|
      label = "#{system.name} cooling stage #{i + 1} of #{stages.size}"
      flow = stage.ratedAirFlowRate.get
      capacity = stage.grossRatedTotalCoolingCapacity.get
      cfm_per_ton = flow / capacity / m_3_per_s_per_w_per_cfm_per_ton
      puts("--- CHECKING: #{label}: #{(flow / clg_flow).round(3)} of the design airflow, #{cfm_per_ton.round(0)} cfm/ton, minimum airflow #{min_ratio.round(3)}")
      assert(flow >= min_airflow * (1 - 1e-6),
             "#{label}: airflow #{flow.round(4)} m3/s is below the unit's minimum airflow #{min_airflow.round(4)} m3/s")
      assert_in_delta(UpgradeHvacRtuAdv.stage_rated_shr(flow, capacity), stage.grossRatedSensibleHeatRatio.get, 1e-6,
                      "#{label}: rated sensible heat ratio does not follow its airflow per capacity")
      full_allowance = 0.666 + ((1.0 - 0.666) * 0.65)
      held_medium_stage = (i == stages.size - 2) && (capacity / stages.last.grossRatedTotalCoolingCapacity.get >= full_allowance - 1e-6)
      next if i == stages.size - 1 || held_medium_stage

      assert(cfm_per_ton.round(0) >= 300 && cfm_per_ton.round(0) <= 450, "#{label}: #{cfm_per_ton.round(0)} cfm/ton is outside 300 to 450")
    end
    stages.each_cons(2) do |lower, higher|
      assert(higher.ratedAirFlowRate.get >= lower.ratedAirFlowRate.get * (1 - 1e-9),
             "#{system.name}: a higher cooling stage moves less air than the stage below it")
      assert(higher.grossRatedTotalCoolingCapacity.get > lower.grossRatedTotalCoolingCapacity.get,
             "#{system.name}: a higher cooling stage has no more capacity than the stage below it")
    end
  end

  # check upgrade specs
  def test_310_psz_ac_with_gas_coil
    osm_name = '310_PSZ-AC with gas coil.osm'
    epw_name = 'TN_KNOXVILLE_723260_12.epw'

    test_name = 'test_310_psz_ac_with_gas_coil'

    puts "\n######\nTEST:#{osm_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each_with_index do |arg, idx|
      temp_arg_var = arg.clone
      if arg.name == 'debug_verbose'
        debug_verbose = arguments[idx].clone
        debug_verbose.setValue(true)
        argument_map[arg.name] = debug_verbose
      else
        argument_map[arg.name] = temp_arg_var
      end
    end
    test_result = verify_adv_rtu(test_name, measure, argument_map, osm_path, epw_path)
  end

  # check upgrade specs
  def test_310_psz_ac_with_electric_coil
    osm_name = '310_PSZ-AC with electric coil.osm'
    epw_name = 'TN_KNOXVILLE_723260_12.epw'

    test_name = 'test_310_psz_ac_with_electric_coil'

    puts "\n######\nTEST:#{osm_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each_with_index do |arg, idx|
      temp_arg_var = arg.clone
      if arg.name == 'debug_verbose'
        debug_verbose = arguments[idx].clone
        debug_verbose.setValue(true)
        argument_map[arg.name] = debug_verbose
      else
        argument_map[arg.name] = temp_arg_var
      end
    end
    test_result = verify_adv_rtu(test_name, measure, argument_map, osm_path, epw_path)
  end

  # check upgrade specs
  def test_310_psz_ac_with_district_hot_water
    osm_name = '310_PSZ-AC with district hot water.osm'
    epw_name = 'VA_MANASSAS_724036_12.epw'

    test_name = 'test_310_psz_ac_with_district_hot_water'

    puts "\n######\nTEST:#{osm_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each_with_index do |arg, idx|
      temp_arg_var = arg.clone
      if arg.name == 'debug_verbose'
        debug_verbose = arguments[idx].clone
        debug_verbose.setValue(true)
        argument_map[arg.name] = debug_verbose
      else
        argument_map[arg.name] = temp_arg_var
      end
    end
    test_result = verify_adv_rtu(test_name, measure, argument_map, osm_path, epw_path)
  end

  # check upgrade specs
  def test_310_psz_ac_with_gas_boiler
    osm_name = '310_PSZ-AC with gas boiler.osm'
    epw_name = 'VA_MANASSAS_724036_12.epw'

    test_name = 'test_310_psz_ac_with_gas_boiler'

    puts "\n######\nTEST:#{osm_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each_with_index do |arg, idx|
      temp_arg_var = arg.clone
      if arg.name == 'debug_verbose'
        debug_verbose = arguments[idx].clone
        debug_verbose.setValue(true)
        argument_map[arg.name] = debug_verbose
      else
        argument_map[arg.name] = temp_arg_var
      end
    end
    test_result = verify_adv_rtu(test_name, measure, argument_map, osm_path, epw_path)
  end

  # check partially applicable model
  def test_310_psz_ac_with_gas_coil_partial_upgrade
    osm_name = '310_PSZ-AC with gas coil.osm'
    epw_name = 'TN_KNOXVILLE_723260_12.epw'

    puts "\n######\nTEST:#{osm_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each do |arg|
      temp_arg_var = arg.clone
      argument_map[arg.name] = temp_arg_var
    end

    # get initial number of applicable air loops
    li_unitary_sys_initial = model.getAirLoopHVACUnitarySystems

    # determine air loops with/without kitchens
    tz_kitchens = []
    kitchen_htg_coils = []
    tz_all_other = []
    nonkitchen_htg_coils = []
    model.getAirLoopHVACUnitarySystems.sort.each do |unitary_sys|
      # skip kitchen spaces
      thermal_zone_names_to_exclude = ['Kitchen', 'kitchen', 'KITCHEN']
      if thermal_zone_names_to_exclude.any? { |word| unitary_sys.name.to_s.include?(word) }
        tz_kitchens << unitary_sys

        # add kitchen heating coil to list
        kitchen_htg_coils << unitary_sys.heatingCoil.get

        next
      end

      # add non kitchen zone and heating coil to list
      tz_all_other << unitary_sys
      # add kitchen heating coil to list
      nonkitchen_htg_coils << unitary_sys.heatingCoil.get
    end

    # Apply the measure to the model and optionally run the model
    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path,
                                                   epw_path, run_model: false, apply: true)
    assert_equal('Success', result.value.valueName)
    model = load_model(model_output_path(__method__))

    # get heating coils from final model for kitchen and non kitchen spaces
    tz_kitchens_final = []
    kitchen_htg_coils_final = []
    tz_all_other_final = []
    nonkitchen_htg_coils_final = []
    model.getAirLoopHVACUnitarySystems.sort.each do |unitary_sys|
      # skip kitchen spaces
      thermal_zone_names_to_exclude = ['Kitchen', 'kitchen', 'KITCHEN']
      if thermal_zone_names_to_exclude.any? { |word| unitary_sys.name.to_s.include?(word) }
        tz_kitchens_final << unitary_sys

        # add kitchen heating coil to list
        kitchen_htg_coils_final << unitary_sys.heatingCoil.get

        next
      end

      # add non kitchen zone and heating coil to list
      tz_all_other_final << unitary_sys
      # add kitchen heating coil to list
      nonkitchen_htg_coils_final << unitary_sys.heatingCoil.get
    end

    # assert no changes to kitchen unitary systems
    assert_equal(tz_kitchens_final, tz_kitchens)

    # assert kitchen spaces still contain gas coils
    kitchen_htg_coils_final.each do |htg_coil|
      assert(htg_coil.to_CoilHeatingGas.is_initialized)
    end
  end

  # check inapplicable model
  def test_310_psz_hp
    # this makes sure measure registers an na for non applicable model
    osm_name = '310_PSZ-HP.osm'
    epw_name = 'NE_Kearney_Muni_725526_16.epw'

    puts "\n######\nTEST:#{osm_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each do |arg|
      temp_arg_var = arg.clone
      argument_map[arg.name] = temp_arg_var
    end

    # Apply the measure to the model and optionally run the model
    result = set_weather_and_apply_measure_and_run(
      __method__,
      measure,
      argument_map,
      osm_path,
      epw_path,
      run_model: false,
      apply: true,
      expected_results: 'NA'
    )
  end

  # check hr=false is not changing exisiting H/ERVs
  def test_380_full_service_restaurant_psz_gas_coil_single_erv_3a_erv_false
    # this makes sure measure registers an na for non applicable model
    osm_name = '370_strip_mall_psz_gas_some_erv_4a.osm'
    epw_name = 'VA_MANASSAS_724036_12.epw'

    puts "\n######\nTEST:#{osm_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each_with_index do |arg, idx|
      temp_arg_var = arg.clone
      if arg.name == 'hr'
        hr = arguments[idx].clone
        hr.setValue(false)
        argument_map[arg.name] = hr
      else
        argument_map[arg.name] = temp_arg_var
      end
    end

    # get baseline ERVs
    ervs_baseline = model.getHeatExchangerAirToAirSensibleAndLatents

    # Apply the measure to the model and optionally run the model
    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path,
                                                   epw_path, run_model: false, apply: true)
    model = load_model(model_output_path(__method__))

    # assert no difference in ERVs in upgrade model
    ervs_upgrade = model.getHeatExchangerAirToAirSensibleAndLatents
    assert_equal(ervs_baseline, ervs_upgrade, 'ERVs should not change when ERV argument is false')
  end

  # check hr=true is changing exisiting H/ERVs
  def test_380_full_service_restaurant_psz_gas_coil_single_erv_3a_erv_true
    # this makes sure measure registers an na for non applicable model
    osm_name = '370_strip_mall_psz_gas_some_erv_4a.osm'
    epw_name = 'VA_MANASSAS_724036_12.epw'

    puts "\n######\nTEST:#{osm_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacRtuAdv.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each_with_index do |arg, idx|
      temp_arg_var = arg.clone
      if arg.name == 'hr'
        hr = arguments[idx].clone
        hr.setValue(true)
        argument_map[arg.name] = hr
      else
        argument_map[arg.name] = temp_arg_var
      end
    end

    # get baseline ERVs
    ervs_baseline = model.getHeatExchangerAirToAirSensibleAndLatents

    # Apply the measure to the model and optionally run the model
    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path,
                                                   epw_path, run_model: false, apply: true)
    model = load_model(model_output_path(__method__))

    # assert no difference in ERVs in upgrade model
    ervs_upgrade = model.getHeatExchangerAirToAirSensibleAndLatents
    refute_equal(ervs_baseline, ervs_upgrade, 'ERVs should change when ERV argument is true')
  end

  # # single building result examples
  # def test_single_building_result_examples
  #   osm_epw_pair = {
  #     '310_PSZ-AC with electric coil.osm' =>
  #       'TN_KNOXVILLE_723260_12.epw'
  #   }

  #   test_name = 'test_single_building_result_examples'

  #   puts "\n######\nTEST:#{test_name}\n######\n"

  #   osm_epw_pair.each_with_index do |(osm_name, epw_name), idx_run|
  #     osm_path = model_input_path(osm_name)
  #     epw_path = epw_input_path(epw_name)

  #     # Create an instance of the measure
  #     measure = UpgradeHvacRtuAdv.new

  #     # Load the model; only used here for populating arguments
  #     model = load_model(osm_path)

  #     # get arguments
  #     arguments = measure.arguments(model)
  #     argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

  #     # populate specific argument for testing
  #     arguments.each_with_index do |arg, idx|
  #       temp_arg_var = arg.clone
  #       case arg.name
  #       when 'hr'
  #         hr = arguments[idx].clone
  #         hr.setValue(false)
  #         argument_map[arg.name] = hr
  #       when 'dcv'
  #         dcv = arguments[idx].clone
  #         dcv.setValue(false)
  #         argument_map[arg.name] = dcv
  #       when 'debug_verbose'
  #         debug_verbose = arguments[idx].clone
  #         debug_verbose.setValue(true)
  #         argument_map[arg.name] = debug_verbose
  #       else
  #         argument_map[arg.name] = temp_arg_var
  #       end
  #     end

  #     # Don't apply the measure to the model and run the model
  #     result = set_weather_and_apply_measure_and_run(
  #       "#{test_name}_#{idx_run}_b",
  #       measure,
  #       argument_map,
  #       osm_path,
  #       epw_path,
  #       run_model: true,
  #       apply: false
  #     )
  #     model = load_model(model_output_path("#{test_name}_#{idx_run}_b"))

  #     # Apply the measure to the model and run the model
  #     result = set_weather_and_apply_measure_and_run(
  #       "#{test_name}_#{idx_run}_u",
  #       measure,
  #       argument_map,
  #       osm_path,
  #       epw_path,
  #       run_model: true,
  #       apply: true
  #     )
  #     model = load_model(model_output_path("#{test_name}_#{idx_run}_u"))
  #   end
  # end

  # ---------------------------------------------------------------------------
  # Fan representation and backup fuel. Both of these were defects measured on
  # this model before the fix; see upgrade_hvac_add_heat_pump_rtu/docs for the
  # matching work on the heat pump RTU measure.
  # ---------------------------------------------------------------------------

  # 90.1-2019 enclosed 4-pole nominal full-load motor efficiencies. A real total fan
  # efficiency must be an impeller efficiency times one of these.
  ASHRAE_MOTOR_EFFICIENCIES_ADV = [0.855, 0.865, 0.895, 0.917, 0.924, 0.93, 0.936,
                                   0.941, 0.95, 0.954, 0.958].freeze

  # The OpenStudio FanVariableVolume default. Seeing this as a FINAL total efficiency
  # means setFanTotalEfficiency was never reached.
  OPENSTUDIO_DEFAULT_FAN_TOTAL_EFF = 0.6045

  # The G*.epw files the rest of this suite references are excluded by .gitignore and
  # are absent from a fresh checkout, so those tests cannot run. This one uses weather
  # that is actually in the repo. It has to be a file whose .ddy carries design days
  # named the way set_weather_and_apply_measure_and_run's filter expects, or that helper
  # strips every design day and its own assertion fails - the NY TMY3 .ddy here contains
  # no design days at all. Los Angeles is the only in-repo option that qualifies without
  # being a climate extreme. Climate does not affect what these tests assert: fan
  # efficiency, part-load coefficients, flow floor and coil fuel are all climate
  # independent.
  def adv_fan_test_paths
    [model_input_path('370_strip_mall_psz_gas_some_erv_4a.osm'),
     epw_input_path('CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw')]
  end

  def adv_apply(test_name, model: nil)
    osm_path, epw_path = adv_fan_test_paths
    measure = UpgradeHvacRtuAdv.new
    src = model || load_model(osm_path)
    arguments = measure.arguments(src)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    wanted = { 'hr' => false, 'dcv' => false, 'debug_verbose' => false }
    arguments.each_with_index do |arg, idx|
      if wanted.key?(arg.name)
        cloned = arguments[idx].clone
        cloned.setValue(wanted[arg.name])
        argument_map[arg.name] = cloned
      else
        argument_map[arg.name] = arg.clone
      end
    end
    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path,
                                          run_model: false, apply: true, model: src)
    load_model(model_output_path(test_name))
  end

  # Total efficiency must be a real impeller times a real motor, and the motor must
  # come from the 90.1 table rather than being inherited from the fan being replaced.
  #
  # Before the fix, setMotorEfficiency followed by fan_change_motor_efficiency was a
  # no-op - that helper derives the impeller from the fan's current total efficiency,
  # which was still the OpenStudio default - so all 48 supply fans on this model came
  # out at exactly 0.6045 regardless of size.
  def test_fan_efficiency_is_impeller_times_motor
    puts "\n######\nTEST:test_fan_efficiency_is_impeller_times_motor\n######\n"
    applied = adv_apply('test_adv_fan_efficiency')
    fans = applied.getFanVariableVolumes
    refute_empty(fans, 'no variable volume supply fans were created')

    fans.each do |fan|
      label = "adv rtu #{fan.name}"
      total = fan.fanEfficiency
      motor = fan.motorEfficiency

      refute_in_delta(OPENSTUDIO_DEFAULT_FAN_TOTAL_EFF, total, 1e-6,
                      "#{label}: total efficiency is still the OpenStudio default " \
                      "#{OPENSTUDIO_DEFAULT_FAN_TOTAL_EFF}; setFanTotalEfficiency was never reached")
      assert(ASHRAE_MOTOR_EFFICIENCIES_ADV.any? { |m| (m - motor).abs < 1e-6 },
             "#{label}: motor efficiency #{motor} is not a 90.1 table value")

      impeller = total / motor
      assert_in_delta(0.65, impeller, 1e-6,
                      "#{label}: implied impeller #{impeller.round(4)} is not the " \
                      'openstudio-standards 0.65')
    end
  end

  # An efficiency upgrade must not change what the building burns. CoilHeatingGas
  # covers natural gas, propane and fuel oil and defaults to NaturalGas, so a fuel oil
  # building previously came out of this measure with natural gas backup coils.
  def test_backup_coil_matches_original_fuel
    puts "\n######\nTEST:test_backup_coil_matches_original_fuel\n######\n"
    osm_path, = adv_fan_test_paths
    %w[FuelOilNo2 Propane NaturalGas].each do |fuel|
      model = load_model(osm_path)
      coils = model.getCoilHeatingGass
      refute_empty(coils, 'test model has no gas-type heating coils to relabel')
      coils.each { |c| c.setFuelType(fuel) }

      applied = adv_apply("test_adv_backup_fuel_#{fuel}", model: model)
      fuels = applied.getCoilHeatingGass.map(&:fuelType).uniq.sort
      refute_empty(fuels, "no gas-type coil survived for original fuel #{fuel}")
      assert_equal([fuel], fuels,
                   "original fuel #{fuel} produced coils burning #{fuels.join(', ')}; " \
                   'this measure must not switch fuels')
    end
  end

  # Static pressure belongs to the duct system, not the equipment, and the 90.1-2016
  # Appendix G Single Zone VAV curve is the sourced representation for this measure.
  # Guard both against drift, and keep the flow floor at or above the 0.40 it specifies.
  def test_fan_curve_and_pressure_are_unchanged
    puts "\n######\nTEST:test_fan_curve_and_pressure_are_unchanged\n######\n"
    applied = adv_apply('test_adv_fan_curve')
    fans = applied.getFanVariableVolumes
    refute_empty(fans)

    expected = UpgradeHvacRtuAdv::SINGLE_ZONE_VAV_FAN_POWER_COEFFICIENTS
    fans.each do |fan|
      label = "adv rtu #{fan.name}"
      actual = [fan.fanPowerCoefficient1, fan.fanPowerCoefficient2, fan.fanPowerCoefficient3,
                fan.fanPowerCoefficient4, fan.fanPowerCoefficient5].map do |c|
        c.is_a?(Numeric) ? c : (c.respond_to?(:is_initialized) && c.is_initialized ? c.get : 0.0)
      end
      expected.each_with_index do |exp, i|
        assert_in_delta(exp, actual[i], 1e-6, "#{label}: fan power coefficient #{i + 1} drifted")
      end
      # Both RTU measures must keep the same variable-speed representation.
      assert_equal([0.027827882, 0.026583195, -0.0870687, 1.03091975, 0.0], expected,
                   'the 90.1-2016 Appendix G Single Zone VAV coefficients have been changed')
      full = actual.each_with_index.sum { |c, i| c * (1.0**i) }
      assert_in_delta(1.0, full, 0.01,
                      "#{label}: part-load curve returns #{full.round(4)} at full flow, expected 1.0")

      min_flow = fan.fanPowerMinimumFlowFraction
      min_flow = min_flow.get if min_flow.respond_to?(:is_initialized) && min_flow.is_initialized
      assert(min_flow >= 0.40 - 1e-6,
             "#{label}: minimum flow fraction #{min_flow} is below the specified 0.40")
      assert(min_flow <= 1.0 + 1e-6, "#{label}: minimum flow fraction #{min_flow} exceeds 1.0")
      assert(fan.pressureRise > 0, "#{label}: static pressure was not carried over")
    end
  end

  # The new terminal's minimum airflow must be the unit's no-load airflow, and at least the minimum outdoor air.
  # Before the fix the terminal had no minimum (zone minimum air flow fraction 0) and an autosized maximum.
  def test_terminal_minimum_is_the_no_load_airflow
    puts "\n######\nTEST:test_terminal_minimum_is_the_no_load_airflow\n######\n"
    applied = adv_apply('test_adv_terminal_minimum')
    assert_terminal_minimum_is_no_load_airflow(applied, 'test_adv_terminal_minimum')
  end

  # The unit's no-load airflow must reach EnergyPlus through the multispeed performance object's no-load ratio.
  # Before the fix no object was assigned, OpenStudio wrote one with a blank ratio, and the fan ran at full airflow
  # whenever there was no load.
  def test_no_load_airflow_ratio_is_set
    puts "\n######\nTEST:test_no_load_airflow_ratio_is_set\n######\n"
    applied = adv_apply('test_adv_no_load_ratio')
    assert_no_load_airflow_ratio(applied, 'test_adv_no_load_ratio')
  end

  # The cooling part-load fraction curve of upgrade_hvac_add_heat_pump_rtu (cool_plf_plr1), read from each of its
  # performance files: [coefficient 1, coefficient 2, coefficient 3, minimum output], which must be the same in all.
  def heat_pump_rtu_cooling_plf_curve
    files = Dir[File.join(File.dirname(__FILE__), '../../upgrade_hvac_add_heat_pump_rtu/resources/*.json')]
    refute_empty(files, 'no performance files of upgrade_hvac_add_heat_pump_rtu found')
    curves = files.map do |file|
      tables = JSON.parse(File.read(file)).dig('tables', 'curves', 'table')
      curve = tables.find { |table| table['name'] == 'cool_plf_plr1' }
      refute_nil(curve, "#{File.basename(file)}: no cool_plf_plr1 curve")
      assert_equal('Quadratic', curve['form'], "#{File.basename(file)}: cool_plf_plr1 is not a quadratic curve")
      [curve['coeff_1'].to_f, curve['coeff_2'].to_f, curve['coeff_3'].to_f, curve['minimum_dependent_variable_output'].to_f]
    end
    assert_equal(1, curves.uniq.size, 'the performance files of upgrade_hvac_add_heat_pump_rtu differ in cool_plf_plr1')
    curves.first
  end

  # Cycling losses and latent degradation of the cooling coil.
  # The stages represent a variable-speed compressor, which modulates between two stages and cycles only below the
  # lowest one: the part-load fraction curve must not apply above the lowest stage. Applied there, it added 9% to the
  # coil's electricity in the records above the lowest stage of an annual test run.
  # Below the lowest stage the part-load fraction curve must be the one upgrade_hvac_add_heat_pump_rtu uses (0.75 +
  # 0.25 x part-load ratio, not below 0.7), one curve object for every unit. The fit of normalized power against
  # part-load ratio used before was held at 0.7 by EnergyPlus and charged 43% more electricity than the load fraction.
  # EnergyPlus' latent degradation model (moisture evaporating from the coil while the compressor is off and the fan
  # runs) must be off at every cooling stage, as it is for the coils of the units this one replaces and of
  # upgrade_hvac_add_heat_pump_rtu. EnergyPlus applies the model only when all four inputs are above 0; the stage
  # data's defaults are 0. Modeled for this unit alone it lowered the compressor's electricity by up to 5% in test
  # buildings and the moisture removed by 4% to 35%.
  def test_cycling_losses_below_the_lowest_stage_only_and_no_latent_degradation
    puts "\n######\nTEST:test_cycling_losses_below_the_lowest_stage_only_and_no_latent_degradation\n######\n"
    applied = adv_apply('test_adv_latent_inputs')
    rtus = adv_rtus(applied)
    refute_empty(rtus, 'no advanced RTUs to check')
    expected_plf = heat_pump_rtu_cooling_plf_curve
    assert_equal([0.75, 0.25, 0.0, 0.7], expected_plf, 'the heat pump RTU cooling part-load fraction curve changed')
    plf_curves = []
    rtus.each do |us|
      coil = us.coolingCoil.get.to_CoilCoolingDXMultiSpeed.get
      refute(coil.applyPartLoadFractiontoSpeedsGreaterthan1, "#{us.name}: cycling losses apply above the lowest stage")
      refute(coil.applyLatentDegradationtoSpeedsGreaterthan1, "#{us.name}: latent degradation applies above the lowest stage")
      coil.stages.each_with_index do |stage, i|
        label = "#{us.name} cooling stage #{i + 1}"
        plf = stage.partLoadFractionCorrelationCurve.to_CurveQuadratic
        assert(plf.is_initialized, "#{label}: the part-load fraction curve is not a quadratic curve")
        plf = plf.get
        plf_curves << plf.handle.to_s
        assert_in_delta(expected_plf[0], plf.coefficient1Constant, 1e-9, "#{label}: part-load fraction curve constant")
        assert_in_delta(expected_plf[1], plf.coefficient2x, 1e-9, "#{label}: part-load fraction curve slope")
        assert_in_delta(expected_plf[2], plf.coefficient3xPOW2, 1e-9, "#{label}: part-load fraction curve quadratic term")
        assert_in_delta(expected_plf[3], optional_value(plf.minimumCurveOutput), 1e-9, "#{label}: part-load fraction curve minimum output")
        assert_in_delta(1.0, plf.evaluate(1.0), 1e-9, "#{label}: part-load fraction at full load")
        assert_in_delta(0.0, stage.nominalTimeforCondensateRemovaltoBegin, 1e-9, "#{label}: nominal time for condensate removal to begin")
        assert_in_delta(0.0, stage.ratioofInitialMoistureEvaporationRateandSteadyStateLatentCapacity, 1e-9, "#{label}: initial moisture evaporation ratio")
        assert_in_delta(0.0, stage.maximumCyclingRate, 1e-9, "#{label}: maximum cycling rate")
        assert_in_delta(0.0, stage.latentCapacityTimeConstant, 1e-9, "#{label}: latent capacity time constant")
      end
    end
    assert_equal(1, plf_curves.uniq.size, 'the units do not share one part-load fraction curve')
    assert_equal(1, applied.getCurveQuadratics.count { |curve| curve.name.to_s == UpgradeHvacRtuAdv::COOLING_PLF_CURVE_NAME },
                 'the part-load fraction curve was created more than once')
    assert_empty(applied.getCurveLinears.select { |curve| curve.name.to_s.end_with?('_plr') },
                 'the normalized power fits are still created in the model')
  end

  # Every cooling stage of every unit must move at least the unit's minimum airflow, with its sensible heat ratio set
  # from its airflow per capacity (see assert_cooling_stages_respect_minimum_airflow).
  def test_cooling_stages_respect_minimum_airflow
    puts "\n######\nTEST:test_cooling_stages_respect_minimum_airflow\n######\n"
    applied = adv_apply('test_adv_stage_airflow')
    rtus = adv_rtus(applied)
    refute_empty(rtus, 'no advanced RTUs to check')
    rtus.each { |us| assert_cooling_stages_respect_minimum_airflow(us) }
  end

  # Annual simulation: the outdoor air controller must see airflow whenever the supply fan runs, and the fan must sit
  # at the no-load airflow while the zone has no load.
  # The model is one zone with no zone exhaust fan, which the outdoor air defect needs: a model with an exhaust fan
  # anywhere keeps its outdoor air whatever the terminal minimum is. The weather is the in-repo Los Angeles file, where
  # the zone spends much of the year with no load.
  def test_outdoor_air_controller_sees_fan_airflow
    test_name = 'test_adv_outdoor_air_delivered'
    puts "\n######\nTEST:#{test_name}\n######\n"
    osm_path = model_input_path('310_PSZ-AC with electric coil.osm')
    epw_path = epw_input_path('CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw')
    measure = UpgradeHvacRtuAdv.new
    model = load_model(osm_path)
    assert_empty(model.getFanZoneExhausts, 'this check needs a model with no zone exhaust fan')

    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    wanted = { 'hr' => false, 'dcv' => false, 'debug_verbose' => false }
    arguments.each do |arg|
      cloned = arg.clone
      cloned.setValue(wanted[arg.name]) if wanted.key?(arg.name)
      argument_map[arg.name] = cloned
    end
    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path,
                                          run_model: true, apply: true)
    applied = load_model(model_output_path(test_name))
    assert_oa_controller_sees_fan_airflow(applied, test_name)
    assert_fan_at_no_load_airflow_without_load(applied, test_name)
    assert_fan_at_least_minimum_airflow_while_cooling(applied, test_name)
  end

  # Annual simulation of a unit whose minimum outdoor air is 90% of its design airflow. At that airflow the low stage
  # would be far above 450 cfm/ton, so it is removed and the unit has two stages, the lower one at the minimum
  # airflow. The outdoor air controller must see airflow whenever the fan runs and the fan must not drop below the
  # minimum airflow while the unit cools.
  def test_high_outdoor_air_unit_drops_the_low_stage
    test_name = 'test_adv_high_outdoor_air'
    puts "\n######\nTEST:#{test_name}\n######\n"
    osm_path = model_input_path('310_PSZ-AC with electric coil.osm')
    epw_path = epw_input_path('CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw')
    measure = UpgradeHvacRtuAdv.new
    model = load_model(osm_path)
    assert_empty(model.getFanZoneExhausts, 'this check needs a model with no zone exhaust fan')

    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    wanted = { 'hr' => false, 'dcv' => false, 'debug_verbose' => false }
    arguments.each do |arg|
      cloned = arg.clone
      cloned.setValue(wanted[arg.name]) if wanted.key?(arg.name)
      argument_map[arg.name] = cloned
    end

    # hard-size the model as the workflow does before an upgrade, then raise each unit's minimum outdoor air
    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path,
                                          run_model: false, apply: false)
    model = _mimic_hardsize_model(load_model(model_output_path(test_name)), "#{run_dir(test_name)}/SR_before")
    model.getAirLoopHVACs.each do |air_loop_hvac|
      controller_oa = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
      controller_oa.setMinimumOutdoorAirFlowRate(0.9 * air_loop_hvac.designSupplyAirFlowRate.get)
    end

    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path,
                                          run_model: true, apply: true, model: model)
    # the model as it was simulated: the model saved after the run has each stage's airflow and capacity replaced by
    # EnergyPlus' own design sizes
    applied = load_model("#{run_dir(test_name)}/in.osm")
    rtus = adv_rtus(applied)
    refute_empty(rtus, "#{test_name}: no advanced RTUs to check")
    rtus.each do |us|
      stages = us.coolingCoil.get.to_CoilCoolingDXMultiSpeed.get.stages
      assert_equal(2, stages.size, "#{us.name}: the low stage was not removed at a minimum airflow of 0.9")
      assert_in_delta(0.9, optional_value(us.supplyFan.get.to_FanVariableVolume.get.fanPowerMinimumFlowFraction), 1e-3,
                      "#{us.name}: the unit's minimum airflow ratio is not the outdoor air share")
      assert_cooling_stages_respect_minimum_airflow(us)
    end
    assert_no_load_airflow_ratio(applied, test_name)
    assert_oa_controller_sees_fan_airflow(applied, test_name)
    assert_fan_at_least_minimum_airflow_while_cooling(applied, test_name)
  end

  # ---------------------------------------------------------------------------
  # What the measure does to each unit, on models that are sized already. These need neither a sizing run nor weather.
  # ---------------------------------------------------------------------------

  # run the measure on a model in memory
  # @return [Array] the result of the runner, and what the measure returned
  def run_measure(model, arguments = {}, measure: UpgradeHvacRtuAdv.new)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(measure.arguments(model))
    arguments.each do |name, value|
      argument = argument_map[name].clone
      argument.setValue(value)
      argument_map[name] = argument
    end
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    returned = measure.run(model, runner, argument_map)
    [runner.result, returned]
  end

  def assert_success(result, returned)
    assert_equal('Success', result.value.valueName, result.errors.map(&:logMessage).join("\n"))
    assert(returned)
  end

  def texts(messages)
    messages.map(&:logMessage)
  end

  def sorted_air_loops(model)
    model.getAirLoopHVACs.sort_by(&:nameString)
  end

  def unit_on(air_loop_hvac)
    units = air_loop_hvac.supplyComponents.map(&:to_AirLoopHVACUnitarySystem).select(&:is_initialized)
    assert_equal(1, units.size, "#{air_loop_hvac.name}: number of units")
    units.first.get
  end

  def outdoor_air_controller(air_loop_hvac)
    air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
  end

  # a coil or fan as its own type
  def typed(component)
    [:to_CoilHeatingGas, :to_CoilHeatingElectric, :to_CoilHeatingWater, :to_CoilHeatingDXSingleSpeed, :to_CoilCoolingDXSingleSpeed, :to_FanOnOff,
     :to_FanVariableVolume].map { |type| component.public_send(type) }.find(&:is_initialized).get
  end

  # give a unit with a single speed cooling coil a size
  # @param oa_ratio [Double] minimum outdoor air flow over the design air flow
  # @return [Double] the design air flow in m3/s
  def size_unit(air_loop_hvac, capacity_w, cfm_per_ton: 400.0, oa_ratio: 0.2)
    airflow = cfm_per_ton * capacity_w * 0.0004719474432 / 3516.8528420667
    unit = unit_on(air_loop_hvac)
    coil = typed(unit.coolingCoil.get)
    assert(coil.setRatedTotalCoolingCapacity(capacity_w))
    assert(coil.setRatedAirFlowRate(airflow))
    assert(air_loop_hvac.setDesignSupplyAirFlowRate(airflow))
    assert(unit.setSupplyAirFlowRateDuringCoolingOperation(airflow))
    assert(unit.setSupplyAirFlowRateDuringHeatingOperation(airflow))
    assert(outdoor_air_controller(air_loop_hvac).setMinimumOutdoorAirFlowRate(oa_ratio * airflow))
    airflow
  end

  def constant_schedule(model, name, value = 1.0)
    schedule = OpenStudio::Model::ScheduleConstant.new(model)
    schedule.setName(name)
    schedule.setValue(value)
    schedule
  end

  # give a zone a space type of its own
  def set_space_type(zone, building_type, space_type_name)
    space_type = OpenStudio::Model::SpaceType.new(zone.model)
    space_type.setStandardsBuildingType(building_type)
    space_type.setStandardsSpaceType(space_type_name)
    zone.spaces.each { |space| assert(space.setSpaceType(space_type)) }
  end

  # the text of an air loop's objects, to see whether anything of it changed
  def air_loop_objects(air_loop_hvac)
    components = air_loop_hvac.components + air_loop_hvac.oaComponents
    components += air_loop_hvac.supplyComponents.map(&:to_AirLoopHVACUnitarySystem).select(&:is_initialized).flat_map do |unit|
      [unit.get.coolingCoil, unit.get.heatingCoil, unit.get.supplementalHeatingCoil, unit.get.supplyFan].select(&:is_initialized).map(&:get)
    end
    components += [air_loop_hvac, air_loop_hvac.sizingSystem]
    components << outdoor_air_controller(air_loop_hvac) if air_loop_hvac.airLoopHVACOutdoorAirSystem.is_initialized
    components.map(&:to_s).sort.uniq
  end

  # what the measure is to keep of a unit, and the handles of what it is to replace
  def unit_before(air_loop_hvac)
    unit = unit_on(air_loop_hvac)
    fan = typed(unit.supplyFan.get)
    heating_coil = typed(unit.heatingCoil.get)
    terminal = air_loop_hvac.thermalZones.first.airLoopHVACTerminal.get
    { availability: unit.availabilitySchedule.get.nameString,
      fan_operation: unit.supplyAirFanOperatingModeSchedule.get.nameString,
      control_zone: unit.controllingZoneorThermostatLocation.get.nameString,
      dehumidification: unit.dehumidificationControlType,
      cooling_airflow: unit.supplyAirFlowRateDuringCoolingOperation.get,
      heating_airflow: unit.supplyAirFlowRateDuringHeatingOperation.get,
      fan_availability: fan.availabilitySchedule.nameString,
      pressure_rise: fan.pressureRise,
      heating: heating_coil_facts(heating_coil),
      design_airflow: air_loop_hvac.designSupplyAirFlowRate.get,
      min_outdoor_air: outdoor_air_controller(air_loop_hvac).minimumOutdoorAirFlowRate.get,
      gone: [unit, fan, unit.coolingCoil.get, unit.supplementalHeatingCoil.get, terminal].map { |object| object.handle.to_s } }
  end

  # type, capacity and performance of a heating coil, and the plant loop it is on
  def heating_coil_facts(coil)
    case coil
    when OpenStudio::Model::CoilHeatingGas
      ['gas', coil.nominalCapacity.get, coil.gasBurnerEfficiency, coil.fuelType, coil.availabilitySchedule.nameString]
    when OpenStudio::Model::CoilHeatingElectric
      ['electric', coil.nominalCapacity.get, coil.efficiency, coil.availabilitySchedule.nameString]
    when OpenStudio::Model::CoilHeatingWater
      ['water', coil.ratedCapacity.get, coil.uFactorTimesAreaValue.get, coil.maximumWaterFlowRate.get, coil.availabilitySchedule.nameString, coil.plantLoop.get.nameString]
    end
  end

  # check a unit the measure replaced
  # @param before [Hash] see unit_before
  # @param backup [Array] type of the backup coil ('electric' or 'gas'), and its fuel for a gas one
  # @param motor_efficiency [Double] of the new fan
  def check_replaced_unit(air_loop_hvac, before, backup:, motor_efficiency:)
    name = air_loop_hvac.nameString
    model = air_loop_hvac.model
    zone = air_loop_hvac.thermalZones.first
    before[:gone].each { |handle| assert(model.getObject(OpenStudio.toUUID(handle)).empty?, "#{name}: a component of the old unit is still in the model") }
    components = air_loop_hvac.supplyComponents.reject { |component| component.to_Node.is_initialized }
    assert_equal(['OS_AirLoopHVAC_OutdoorAirSystem', 'OS_AirLoopHVAC_UnitarySystem'], components.map { |component| component.iddObjectType.valueName }, name)

    # the unit
    unit = unit_on(air_loop_hvac)
    assert_equal("#{zone.name} RTU SZ-VAV high-efficiency", unit.nameString)
    assert_equal([before[:availability], before[:fan_operation], before[:control_zone], before[:dehumidification], 'Load', 'DrawThrough'],
                 [unit.availabilitySchedule.get.nameString, unit.supplyAirFanOperatingModeSchedule.get.nameString, unit.controllingZoneorThermostatLocation.get.nameString,
                  unit.dehumidificationControlType, unit.controlType, unit.fanPlacement.get], name)
    assert_in_delta(50.0, unit.maximumSupplyAirTemperature.get, 1e-9, name)
    assert_in_delta(1.0, unit.dXHeatingCoilSizingRatio, 1e-9, name)
    assert_in_delta(before[:cooling_airflow], unit.supplyAirFlowRateDuringCoolingOperation.get, 1e-9, name)
    assert_in_delta(before[:heating_airflow], unit.supplyAirFlowRateDuringHeatingOperation.get, 1e-9, name)
    min_ratio = [0.4, before[:min_outdoor_air] / before[:design_airflow]].max
    assert_in_delta(min_ratio * before[:design_airflow], unit.supplyAirFlowRateWhenNoCoolingorHeatingisRequired.get, 1e-9, name)
    performance = unit.designSpecificationMultispeedObject.get
    refute(performance.singleModeOperation, name)
    assert_in_delta([min_ratio * before[:design_airflow] / before[:cooling_airflow], 1.0].min, performance.noLoadSupplyAirflowRateRatio, 1e-9, name)

    # the fan
    fan = unit.supplyFan.get.to_FanVariableVolume.get
    assert_equal(["#{name} VFD Fan", before[:fan_availability], 'Fraction'], [fan.nameString, fan.availabilitySchedule.nameString, fan.fanPowerMinimumFlowRateInputMethod])
    assert_in_delta(before[:pressure_rise], fan.pressureRise, 1e-9, name)
    assert_in_delta(motor_efficiency, fan.motorEfficiency, 1e-9, "#{name}: motor efficiency")
    assert_in_delta(0.65 * motor_efficiency, fan.fanTotalEfficiency, 1e-9, "#{name}: fan efficiency")
    assert_in_delta(min_ratio, fan.fanPowerMinimumFlowFraction, 1e-9, name) if min_ratio <= 1.0

    # the heating coil stays, in the new unit
    heating_coil = typed(unit.heatingCoil.get)
    assert_equal(before[:heating], heating_coil_facts(heating_coil), "#{name}: heating coil")
    assert_equal(unit.handle, heating_coil.containingHVACComponent.get.handle, name)

    # the backup coil
    backup_coil = typed(unit.supplementalHeatingCoil.get)
    assert_equal('Always On Discrete', backup_coil.availabilitySchedule.nameString, name)
    assert_in_delta(before[:heating][1], backup_coil.nominalCapacity.get, 0.01, "#{name}: the backup has the capacity of the heating coil")
    if backup.first == 'electric'
      assert_instance_of(OpenStudio::Model::CoilHeatingElectric, backup_coil, name)
      assert_equal("#{name} electric resistance backup coil", backup_coil.nameString)
      assert_in_delta(1.0, backup_coil.efficiency, 1e-9, name)
    else
      assert_instance_of(OpenStudio::Model::CoilHeatingGas, backup_coil, name)
      assert_equal(["#{name} #{backup.last} backup coil", backup.last], [backup_coil.nameString, backup_coil.fuelType])
      assert_in_delta(0.8, backup_coil.gasBurnerEfficiency, 1e-9, name)
    end

    # the terminal
    terminal = zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.get
    assert_equal("#{zone.name} VAV Terminal", terminal.nameString)
    assert_equal(1, air_loop_hvac.demandComponents.count { |component| component.iddObjectType.valueName.include?('AirTerminal') }, name)
    assert_in_delta(before[:design_airflow], terminal.maximumAirFlowRate.get, 1e-9, name)
    assert_in_delta([min_ratio, 1.0].min, terminal.zoneMinimumAirFlowFraction, 1e-9, name)

    # the system
    assert_equal('VAV', air_loop_hvac.sizingSystem.centralCoolingCapacityControlMethod, name)
    assert(outdoor_air_controller(air_loop_hvac).maximumFractionofOutdoorAirSchedule.empty?, "#{name}: a maximum outdoor air fraction is left")
    assert_in_delta(before[:min_outdoor_air], outdoor_air_controller(air_loop_hvac).minimumOutdoorAirFlowRate.get, 1e-9, name)
    assert_in_delta(before[:design_airflow], air_loop_hvac.designSupplyAirFlowRate.get, 1e-9, name)
  end

  # Each kind of heating the measure is for: the unit, its fan, its cooling and backup coil and the terminal are new, the
  # heating coil and what controls the unit stay. The electric coil, the furnace and the water coil keep their performance, and
  # the water coil stays on its hot water loop. The motor efficiencies are those of ASHRAE 90.1-2019 table 10.8-1 (enclosed, 4 poles)
  # for the next motor size above 1.1 times the brake horsepower, which is the design air flow times the pressure rise over the
  # impeller efficiency of 0.65.
  def test_units_are_replaced
    puts "\n######\nTEST:test_units_are_replaced\n######\n"
    # the smaller unit is given 500 Pa and 90% of its air flow for heating: 0.66 m3/s are 0.75 hp and 0.87 m3/s are 0.99 hp
    { '310_PSZ-AC with gas boiler.osm' => ['water', ['electric'], [0.855, 0.865]],
      '310_PSZ-AC with electric coil.osm' => ['electric', ['electric'], [0.855]],
      '380_Small_Office_psz_gas_1zone_6b.osm' => ['gas', ['gas', 'Propane'], [0.855, 0.855]] }.each do |osm_name, (heating, backup, motor_efficiencies)|
      model = load_model(model_input_path(osm_name))
      model.getCoilHeatingGass.each { |coil| assert(coil.setFuelType('Propane') && coil.setGasBurnerEfficiency(0.77)) }
      air_loops = sorted_air_loops(model)
      unit = unit_on(air_loops.first)
      fan = typed(unit.supplyFan.get)
      assert(unit.setAvailabilitySchedule(constant_schedule(model, 'Unit Hours')))
      assert(fan.setAvailabilitySchedule(constant_schedule(model, 'Fan Hours')))
      assert(fan.setPressureRise(500.0))
      assert(unit.setDehumidificationControlType('Multimode'))
      assert(unit.setSupplyAirFlowRateDuringHeatingOperation(0.9 * unit.supplyAirFlowRateDuringHeatingOperation.get))
      before = air_loops.map { |air_loop_hvac| unit_before(air_loop_hvac) }
      assert_equal([heating], before.map { |facts| facts[:heating].first }.uniq, osm_name)
      water_users = model.getPlantLoops.to_h { |loop| [loop.nameString, loop.demandComponents.count { |component| component.to_CoilHeatingWater.is_initialized }] }

      result, returned = run_measure(model)
      assert_success(result, returned)
      assert_empty(texts(result.warnings), osm_name)
      air_loops.each_with_index { |air_loop_hvac, i| check_replaced_unit(air_loop_hvac, before[i], backup: backup, motor_efficiency: motor_efficiencies[i]) }

      # nothing is left of the old units and nothing is there twice
      assert_equal(water_users, model.getPlantLoops.to_h { |loop| [loop.nameString, loop.demandComponents.count { |component| component.to_CoilHeatingWater.is_initialized }] })
      count = air_loops.size
      assert_equal([count, count, 0, count, 0, count], [model.getAirLoopHVACUnitarySystems, model.getFanVariableVolumes, model.getFanOnOffs, model.getCoilCoolingDXMultiSpeeds,
                                                        model.getCoilCoolingDXSingleSpeeds, model.getUnitarySystemPerformanceMultispeeds].map(&:size), osm_name)
      assert_equal(2 * count, model.getCoilHeatingGass.size + model.getCoilHeatingElectrics.size + model.getCoilHeatingWaters.size, osm_name)
      assert_equal(model.getCoilCoolingDXMultiSpeeds.sum { |coil| coil.stages.size }, model.getCoilCoolingDXMultiSpeedStageDatas.size)

      area = air_loops.sum { |air_loop_hvac| air_loop_hvac.thermalZones.first.floorArea * air_loop_hvac.thermalZones.first.multiplier }
      assert_equal("The building has #{count} applicable air loops (out of the total #{count} airloops in the model) that will be replaced with high-efficiency RTUs, serving #{area.round(0)} m2 of floor area. The remaning airloops were determined to be not applicable.",
                   result.initialCondition.get.logMessage)
      assert_equal("The building finished with high-efficiency RTUs replacing the HVAC equipment for #{count} air loops.", result.finalCondition.get.logMessage)
    end
  end

  # The performance of the cooling coil by the size of the unit, below and above each limit of the size classes (39,564.59 W and
  # 70,337.06 W, 11.25 and 20 tons). Every unit has 400 cfm/ton and 20% outdoor air. Expected, worked out from the
  # regressions and curves in the resources folder:
  # - COP of the high stage: the regression over capacity, divided by the energy input ratio at the air flow of the unit over
  #   the one of the products behind it, for example for 30,000 W: 4.26 - 0.0000027392 x 30,000 = 4.17782, and
  #   400 / (457.77 - 0.0030642 x 30,000) = 1.0934, where the ratio is 0.97397. 4.17782 / 0.97397 = 4.2895
  # - COP of the medium and low stage: 1.096739 and 1.130014 times that
  # - capacity and air flow: 66.6% of the high stage for the medium one. The low stage moves the minimum of 40% of the air, and has
  #   40% x 400 / 450 of the capacity, which keeps it at 450 cfm/ton
  # - sensible heat ratio: 0.7577 at 400 and 0.7985 at 450 cfm/ton
  def test_cooling_coil_by_unit_size
    puts "\n######\nTEST:test_cooling_coil_by_unit_size\n######\n"
    # capacity (W) => size class in the names of the curves, COP of the high stage, crankcase heater (W), motor efficiency
    expected = { 30_000.0 => ['0_11', 4.2895, 53.9385, 0.895], 39_564.5 => ['0_11', 4.3158, 64.9266, 0.895], 39_564.7 => ['11_20', 4.17103, 64.9268, 0.895],
                 60_000.0 => ['11_20', 4.04752, 85.8201, 0.895], 70_337.0 => ['11_20', 3.98471, 95.4643, 0.917], 70_337.2 => ['20_9999', 3.79096, 95.4645, 0.917],
                 120_000.0 => ['20_9999', 3.79662, 136.5461, 0.917] }
    model = load_model(model_input_path('380_small_office_psz_gas_coil_7A.osm'))
    sized = sorted_air_loops(model).first(expected.size).zip(expected.keys)
    airflows = sized.to_h { |air_loop_hvac, capacity_w| [capacity_w, size_unit(air_loop_hvac, capacity_w)] }
    result, returned = run_measure(model)
    assert_success(result, returned)

    sized.each do |air_loop_hvac, capacity_w|
      size_class, cop, crankcase_w, motor_efficiency = expected[capacity_w]
      unit = unit_on(air_loop_hvac)
      assert_in_delta(motor_efficiency, unit.supplyFan.get.to_FanVariableVolume.get.motorEfficiency, 1e-9, "#{capacity_w} W")
      coil = unit.coolingCoil.get.to_CoilCoolingDXMultiSpeed.get
      assert_equal(["#{air_loop_hvac.name} Adv RTU Cooling Coil", 'AirCooled', 'Electricity', 'Always On Discrete'],
                   [coil.nameString, coil.condenserType, coil.fuelType, coil.availabilitySchedule.get.nameString])
      assert_in_delta(crankcase_w, coil.crankcaseHeaterCapacity, 1e-3, "#{capacity_w} W")
      assert_in_delta(4.4, coil.maximumOutdoorDryBulbTemperatureforCrankcaseHeaterOperation, 1e-9)
      assert_in_delta(-25.0, coil.minimumOutdoorDryBulbTemperatureforCompressorOperation, 1e-9)
      # the large units have no energy input ratio data of their own for the lower stages, and use those of the high stage
      stages = [['low', 0.4 * 400 / 450, 0.4, 0.79852, 1.130014], ['med', 0.666, 0.666, 0.75769, 1.096739], ['high', 1.0, 1.0, 0.75769, 1.0]]
      assert_equal(stages.size, coil.stages.size)
      coil.stages.zip(stages).each do |stage, (stage_name, capacity_fraction, flow_fraction, sensible_heat_ratio, cop_ratio)|
        label = "#{capacity_w} W, #{stage_name} stage"
        assert_in_delta(capacity_fraction * capacity_w, stage.grossRatedTotalCoolingCapacity.get, 0.01, label)
        assert_in_delta(flow_fraction * airflows[capacity_w], stage.ratedAirFlowRate.get, 1e-6, label)
        assert_in_delta(sensible_heat_ratio, stage.grossRatedSensibleHeatRatio.get, 1e-4, label)
        assert_in_delta(cop * cop_ratio, stage.grossRatedCoolingCOP, 1e-4, label)
        assert_in_delta(773.3, stage.ratedEvaporatorFanPowerPerVolumeFlowRate2017, 1e-9, label)
        assert_in_delta(0.9, stage.evaporativeCondenserEffectiveness, 1e-9, label)
        eir_stage_name = size_class == '20_9999' ? 'high' : stage_name
        curves = [stage.totalCoolingCapacityFunctionofTemperatureCurve, stage.totalCoolingCapacityFunctionofFlowFractionCurve,
                  stage.energyInputRatioFunctionofTemperatureCurve, stage.energyInputRatioFunctionofFlowFractionCurve]
        assert_equal(["lookup_rtu_adv_capacity_#{size_class}_#{stage_name}", "poly_rtu_adv_capacity_#{size_class}_#{stage_name}",
                      "lookup_rtu_adv_eir_#{size_class}_#{eir_stage_name}", "poly_rtu_adv_eir_#{size_class}_#{eir_stage_name}"], curves.map { |curve| curve_data_name(curve) }, label)
        curves.each { |curve| check_curve_against_data(curve) }
      end
    end
    # each curve is in the model once, however many units use it
    names = model.getCurves.map(&:nameString).grep(/rtu_adv/)
    assert_equal(names.uniq.sort, names.sort)
  end

  # The name of the record of a performance curve. The measure used to make a table of the same data again for each lower stage of the
  # large units, and OpenStudio added a number to the name of the second and third.
  def curve_data_name(curve)
    curve.nameString.sub(/ \d+\z/, '')
  end

  # check a performance curve in the model against its record in the resources folder, point by point
  def check_curve_against_data(curve)
    @curve_data ||= Dir["#{__dir__}/../resources/*.json"].flat_map { |file| JSON.parse(File.read(file)).dig('tables', 'curves', 'table') }.to_h { |data| [data['name'], data] }
    data = @curve_data.fetch(curve_data_name(curve))
    if curve.to_TableLookup.is_initialized
      table = curve.to_TableLookup.get
      variables = table.independentVariables
      points = data.select { |key, _value| key.start_with?('data_point') }.values.map { |point| point.split(',').map(&:to_f) }
      assert_equal(points.size, table.outputValues.size, curve.nameString)
      points.each do |wet_bulb, dry_bulb, output|
        # the output of the last independent variable varies first
        i = (variables[0].values.index { |value| (value - wet_bulb).abs < 1e-9 } * variables[1].values.size) + variables[1].values.index { |value| (value - dry_bulb).abs < 1e-9 }
        assert_in_delta(output, table.outputValues[i] / table.normalizationDivisor, 1e-9, "#{curve.name} at #{wet_bulb} and #{dry_bulb} C")
      end
      limits = variables.map { |variable| [variable.minimumValue.get, variable.maximumValue.get] }
      assert_equal([1, 2].map { |i| [data["minimum_independent_variable_#{i}"], data["maximum_independent_variable_#{i}"]].map(&:to_f) }, limits, curve.nameString)
    else
      polynomial = curve.to_CurveCubic.get
      low, high = [data['minimum_independent_variable_1'], data['maximum_independent_variable_1']].map(&:to_f)
      output_limits = [data['minimum_dependent_variable_output'] || -1e9, data['maximum_dependent_variable_output'] || 1e9].map(&:to_f)
      [low, (low + high) / 2, high].each do |x|
        expected = data['coeff_1'].to_f + (data['coeff_2'].to_f * x) + (data['coeff_3'].to_f * (x**2)) + (data['coeff_4'].to_f * (x**3))
        assert_in_delta(expected.clamp(*output_limits), polynomial.evaluate(x), 1e-9, curve.nameString)
      end
      assert_in_delta(polynomial.evaluate(low), polynomial.evaluate(low - 0.1), 1e-9, "#{curve.name} below its limit")
      assert_in_delta(polynomial.evaluate(high), polynomial.evaluate(high + 0.1), 1e-9, "#{curve.name} above its limit")
    end
  end

  # The minimum air flow of a unit is 40% of the design air flow, or its minimum outdoor air where that is more, up to units that
  # take more outdoor air than their design air flow. The fan, the terminal, the air flow without load and the cooling stages
  # follow it (see test_cooling_stage_flows_and_capacities for the stages). Every unit has 30,000 W and 400 cfm/ton.
  def test_minimum_airflow_follows_outdoor_air
    puts "\n######\nTEST:test_minimum_airflow_follows_outdoor_air\n######\n"
    full_allowance = 0.666 + (0.334 * 0.65)
    # outdoor air ratio => minimum air flow ratio of the fan and terminal, and [air flow, capacity] of each cooling stage over the high stage
    expected = { 0.0 => [0.4, 0.4, [[0.4, 0.35556], [0.666, 0.666], [1.0, 1.0]]],
                 0.39 => [0.4, 0.4, [[0.4, 0.35556], [0.666, 0.666], [1.0, 1.0]]],
                 0.6 => [0.6, 0.6, [[0.6, 0.53333], [0.666, 0.666], [1.0, 1.0]]],
                 0.9 => [0.9, 0.9, [[0.9, 0.8], [1.0, 1.0]]],
                 1.0 => [1.0, 1.0, [[1.0, full_allowance], [1.0, 1.0]]],
                 # TODO: the fan refuses a minimum above 1 and keeps the 0 it has when it is new
                 1.2 => [0.0, 1.0, [[1.0, full_allowance], [1.0, 1.0]]] }
    model = load_model(model_input_path('380_small_office_psz_gas_coil_7A.osm'))
    sized = sorted_air_loops(model).first(expected.size).zip(expected.keys)
    # TODO: a unit with more than 55% outdoor air whose fan cycles at night is meant to be left as it is, but is replaced as well
    night_cycling = OpenStudio::Model::ScheduleRuleset.new(model, 1.0)
    OpenStudio::Model::ScheduleRule.new(night_cycling).daySchedule.addValue(OpenStudio::Time.new(0, 24, 0, 0), 0.0)
    airflows = sized.to_h do |air_loop_hvac, oa_ratio|
      assert(unit_on(air_loop_hvac).setSupplyAirFanOperatingModeSchedule(night_cycling))
      assert(outdoor_air_controller(air_loop_hvac).setMaximumFractionofOutdoorAirSchedule(constant_schedule(model, "Limit #{oa_ratio}", 0.7)))
      [oa_ratio, size_unit(air_loop_hvac, 30_000.0, oa_ratio: oa_ratio)]
    end
    result, returned = run_measure(model)
    assert_success(result, returned)

    sized.each do |air_loop_hvac, oa_ratio|
      fan_minimum, terminal_minimum, stages = expected[oa_ratio]
      airflow = airflows[oa_ratio]
      label = "outdoor air ratio #{oa_ratio}"
      unit = unit_on(air_loop_hvac)
      assert_in_delta(fan_minimum, unit.supplyFan.get.to_FanVariableVolume.get.fanPowerMinimumFlowFraction, 1e-9, label)
      terminal = air_loop_hvac.thermalZones.first.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.get
      assert_in_delta(terminal_minimum, terminal.zoneMinimumAirFlowFraction, 1e-9, label)
      assert_in_delta([0.4, oa_ratio].max * airflow, unit.supplyAirFlowRateWhenNoCoolingorHeatingisRequired.get, 1e-9, label)
      assert_in_delta([0.4, oa_ratio].max.clamp(0.0, 1.0), unit.designSpecificationMultispeedObject.get.noLoadSupplyAirflowRateRatio, 1e-9, label)
      assert(outdoor_air_controller(air_loop_hvac).maximumFractionofOutdoorAirSchedule.empty?, label)
      actual = unit.coolingCoil.get.to_CoilCoolingDXMultiSpeed.get.stages.map { |stage| [stage.ratedAirFlowRate.get / airflow, stage.grossRatedTotalCoolingCapacity.get / 30_000.0] }
      assert_equal(stages.size, actual.size, label)
      stages.flatten.zip(actual.flatten).each { |value, is| assert_in_delta(value, is, 1e-5, label) }
    end
    names = sized.to_h { |air_loop_hvac, oa_ratio| [oa_ratio, air_loop_hvac.nameString] }
    # 400 cfm/ton x 1 / 0.8831 is 453 cfm/ton
    assert_equal([[0.9, 'cooling stage 1 removed, above 450 cfm/ton at the unit\'s minimum airflow (0.9 of the design airflow).'],
                  [1.0, 'cooling stage 1 removed, above 450 cfm/ton at the unit\'s minimum airflow (1.0 of the design airflow).'],
                  [1.0, 'cooling stage 2 at 453 cfm/ton left outside the 300 to 450 cfm/ton limits (minimum airflow 1.0 of the design airflow).'],
                  [1.2, 'cooling stage 1 removed, above 450 cfm/ton at the unit\'s minimum airflow (1.2 of the design airflow).'],
                  [1.2, 'cooling stage 2 at 453 cfm/ton left outside the 300 to 450 cfm/ton limits (minimum airflow 1.2 of the design airflow).']]
                   .map { |oa_ratio, text| "#{names[oa_ratio]}: #{text}" }.sort,
                 texts(result.warnings).select { |text| names.values.any? { |name| text.start_with?("#{name}:") } }.sort)
  end

  # Systems the measure is not for stay as they are, beside ones it changes in the same model.
  def test_air_loops_left_alone
    puts "\n######\nTEST:test_air_loops_left_alone\n######\n"
    model = load_model(model_input_path('380_small_office_psz_gas_coil_7A.osm'))
    air_loops = sorted_air_loops(model)
    zone_of = ->(air_loop_hvac) { air_loop_hvac.thermalZones.first }
    changes = {
      'heat pump in its name' => ->(air_loop) { air_loop.setName('Office Heat Pump') },
      'HP in its name' => ->(air_loop) { air_loop.setName('Office PSZ-HP') },
      'data center' => ->(air_loop) { air_loop.setName('Data Center PSZ-AC') },
      'VAV' => ->(air_loop) { air_loop.setName('Office PVAV') },
      'kitchen' => ->(air_loop) { set_space_type(zone_of.call(air_loop), 'FullServiceRestaurant', 'Kitchen') },
      'DOAS' => lambda do |air_loop|
        air_loop.setName('Office DOAS')
        assert(air_loop.sizingSystem.setAllOutdoorAirinCooling(true) && air_loop.sizingSystem.setAllOutdoorAirinHeating(true))
      end,
      'no outdoor air system' => ->(air_loop) { air_loop.airLoopHVACOutdoorAirSystem.get.remove },
      'evaporative cooler' => ->(air_loop) { assert(OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(model, model.alwaysOnDiscreteSchedule).addToNode(air_loop.supplyOutletNode)) },
      'DX heating' => ->(air_loop) { assert(unit_on(air_loop).setHeatingCoil(OpenStudio::Model::CoilHeatingDXSingleSpeed.new(model))) },
      'chilled water' => ->(air_loop) { assert(unit_on(air_loop).setCoolingCoil(OpenStudio::Model::CoilCoolingWater.new(model))) },
      'no heating coil' => ->(air_loop) { unit_on(air_loop).resetHeatingCoil },
      'two zones' => lambda do |air_loop|
        assert(air_loop.addBranchForZone(OpenStudio::Model::ThermalZone.new(model), OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule)))
      end,
      'zone without a thermostat' => ->(air_loop) { zone_of.call(air_loop).resetThermostatSetpointDualSetpoint }
    }
    changed = changes.keys.zip(air_loops).to_h
    changes.each { |what, change| change.call(changed[what]) }
    # all outdoor air alone does not make a DOAS
    all_outdoor_air = air_loops[changes.size]
    all_outdoor_air.sizingSystem.setAllOutdoorAirinCooling(true)
    all_outdoor_air.sizingSystem.setAllOutdoorAirinHeating(true)
    before = changed.transform_values { |air_loop_hvac| air_loop_objects(air_loop_hvac) }

    result, returned = run_measure(model, { 'hr' => true, 'dcv' => true })
    assert_success(result, returned)
    changed.each { |what, air_loop_hvac| assert_equal(before[what], air_loop_objects(air_loop_hvac), "#{what}: the air loop was changed") }
    replaced = air_loops.drop(changes.size)
    assert_equal(replaced.map { |air_loop_hvac| "#{zone_of.call(air_loop_hvac).name} RTU SZ-VAV high-efficiency" }.sort, adv_rtus(model).map(&:nameString).sort)
    assert_includes(result.initialCondition.get.logMessage, "The building has #{replaced.size} applicable air loops (out of the total #{air_loops.size} airloops in the model)")
    assert_includes(texts(result.warnings), "No heating coil was found for air loop: #{changed['no heating coil'].name} - this equipment will be skipped.")
  end

  # A model with nothing to replace is not applicable and stays as it is
  def test_not_applicable_changes_nothing
    puts "\n######\nTEST:test_not_applicable_changes_nothing\n######\n"
    model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
    # sized, so that there is no sizing run
    # TODO: the measure makes a sizing run and applies its sizes to the model before it finds that no air loop is applicable.
    # An air loop without outdoor air is found not to be applicable before that, but the sizing run is made all the same
    model.getAirLoopHVACs.each { |air_loop_hvac| air_loop_hvac.setName("#{air_loop_hvac.name} HP") }
    before = model.to_s
    sizing_runs = with_sizing_run_answer(true) do
      result, returned = run_measure(model, { 'hr' => true, 'dcv' => true })
      assert(returned)
      assert_equal('NA', result.value.valueName)
      assert_equal(['No applicable air loops in model. No changes will be made.'], texts(result.info).grep(/applicable/) )
      assert_includes(texts(result.info), 'sizing summary: sizing run needed')
    end
    assert_equal(1, sizing_runs)
    assert_equal(before, model.to_s)
  end

  # answers for the sizing run of the measure
  module SizingRunAnswer
    class << self
      attr_accessor :answer, :count
    end

    def model_run_sizing_run(*arguments)
      return super if SizingRunAnswer.answer.nil?

      SizingRunAnswer.count += 1
      SizingRunAnswer.answer
    end
  end
  Standard.prepend(SizingRunAnswer)

  # @return [Integer] number of sizing runs the block asked for
  def with_sizing_run_answer(answer)
    SizingRunAnswer.answer = answer
    SizingRunAnswer.count = 0
    yield
    SizingRunAnswer.count
  ensure
    SizingRunAnswer.answer = nil
  end

  # A model that has its sizes needs no sizing run, one without does, and the measure stops when that fails
  def test_sizing_run_only_without_sizes
    puts "\n######\nTEST:test_sizing_run_only_without_sizes\n######\n"
    { [] => 0, ['outdoor air'] => 1, ['supply air'] => 1, ['cooling'] => 1, ['heating'] => 1 }.each do |missing, expected|
      model = load_model(model_input_path('310_PSZ-AC with electric coil.osm'))
      air_loop_hvac = model.getAirLoopHVACs.first
      unit = unit_on(air_loop_hvac)
      outdoor_air_controller(air_loop_hvac).autosizeMinimumOutdoorAirFlowRate if missing.include?('outdoor air')
      air_loop_hvac.autosizeDesignSupplyAirFlowRate if missing.include?('supply air')
      typed(unit.coolingCoil.get).autosizeRatedTotalCoolingCapacity if missing.include?('cooling')
      typed(unit.heatingCoil.get).autosizeNominalCapacity if missing.include?('heating')
      sizing_runs = with_sizing_run_answer(false) do
        _, returned = run_measure(model)
        assert_equal(expected.zero?, returned, missing.to_s)
      end
      assert_equal(expected, sizing_runs, missing.to_s)
      assert_equal(expected.zero?, !adv_rtus(model).empty?, missing.to_s)
    end
  end

  # The backup of a unit heated by electricity or hot water is electric resistance (see test_units_are_replaced) if no air loop of the building
  # burns a fuel.
  # TODO: with one furnace anywhere in the building, also in a kitchen whose unit stays, the other units get a gas furnace as
  # backup. It burns natural gas whatever the furnace burns, and a warning says so
  def test_backup_in_a_building_with_two_kinds_of_heating
    puts "\n######\nTEST:test_backup_in_a_building_with_two_kinds_of_heating\n######\n"
    model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
    model.getCoilHeatingGass.each { |coil| assert(coil.setFuelType('Propane')) }
    electric, propane = sorted_air_loops(model)
    unit = unit_on(electric)
    coil = OpenStudio::Model::CoilHeatingElectric.new(model)
    coil.setNominalCapacity(9_000.0)
    old_coil = unit.heatingCoil.get
    assert(unit.setHeatingCoil(coil))
    old_coil.remove
    before = [electric, propane].map { |air_loop_hvac| unit_before(air_loop_hvac) }
    result, returned = run_measure(model)
    assert_success(result, returned)
    check_replaced_unit(electric, before[0], backup: ['gas', 'NaturalGas'], motor_efficiency: 0.855)
    check_replaced_unit(propane, before[1], backup: ['gas', 'Propane'], motor_efficiency: 0.855)
    assert_equal(["Could not determine the original combustion fuel for #{electric.name}; backup coil defaults to NaturalGas."], texts(result.warnings))
  end

  # Demand control ventilation is added when asked for, to the air loops upgrade_hvac_dcv adds it to
  def test_demand_control_ventilation
    puts "\n######\nTEST:test_demand_control_ventilation\n######\n"
    [false, true].each do |dcv|
      model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
      corridor, office = sorted_air_loops(model)
      set_space_type(corridor.thermalZones.first, 'Office', 'Corridor')
      airflow = [corridor, office].to_h { |air_loop_hvac| [air_loop_hvac, size_unit(air_loop_hvac, 30_000.0, oa_ratio: 0.5)] }
      result, returned = run_measure(model, { 'dcv' => dcv })
      assert_success(result, returned)
      [corridor, office].each do |air_loop_hvac|
        controller = outdoor_air_controller(air_loop_hvac)
        added = dcv && air_loop_hvac == office
        assert_equal(added, controller.controllerMechanicalVentilation.demandControlledVentilation, "#{air_loop_hvac.name}, dcv #{dcv}")
        assert_in_delta(added ? 0.0 : 0.5 * airflow[air_loop_hvac], controller.minimumOutdoorAirFlowRate.get, 1e-9, "#{air_loop_hvac.name}, dcv #{dcv}")
        # the unit is made for the outdoor air it had
        assert_in_delta(0.5, unit_on(air_loop_hvac).supplyFan.get.to_FanVariableVolume.get.fanPowerMinimumFlowFraction, 1e-9)
      end
      assert_equal(dcv ? ["DCV not added to '#{corridor.name}': the air loop serves only space types this measure excludes."] : [], texts(result.info).grep(/DCV not added/))
      office.thermalZones.first.spaces.each do |space|
        rates = space.designSpecificationOutdoorAir.get
        assert(rates.outdoorAirFlowperPerson > 0, 'demand control needs an outdoor air rate per person') if dcv
      end
    end
  end

  # effectiveness of the wheels at fractions of the nominal air flow, by air flow fraction. 90% of the air flow returns to the unit.
  # At 100% these are 0.9 times the 0.75, 0.61, 0.75 and 0.55 of the ERV and the 0.84 and 0.83 of the HRV that the measure states.
  # TODO: at 75% the measure states 0.702, 0.612, 0.702 and 0.54 for the ERV and 0.774 and 0.756 for the HRV. The wheels have other
  # values there, because the measure sets the values on curves that stay divided by the 0.7, 0.6, 0.75 and 0.6 the standards
  # give a new wheel. From 3.4 times the nominal air flow on, the HRV recovers no heat, which stops it. EnergyPlus divides the
  # air flow of a wheel by the part load ratio of a cycling fan, so it gets there
  EFFECTIVENESS = {
    'ERV' => { ['sensible', 'Heating'] => { 0.75 => 0.676929, 1.0 => 0.675, 3.4 => 0.656486, 10.0 => 0.605571 },
               ['latent', 'Heating'] => { 0.75 => 0.55998, 1.0 => 0.549, 3.4 => 0.443592, 10.0 => 0.15372 },
               ['sensible', 'Cooling'] => { 0.75 => 0.6318, 1.0 => 0.675, 3.4 => 1.08972, 10.0 => 2.2302 },
               ['latent', 'Cooling'] => { 0.75 => 0.4455, 1.0 => 0.495, 3.4 => 0.9702, 10.0 => 2.277 } },
    'HRV' => { ['sensible', 'Heating'] => { 0.75 => 0.83592, 1.0 => 0.756, 3.4 => 0.0, 10.0 => 0.0 },
               ['latent', 'Heating'] => { 0.75 => 0.0, 1.0 => 0.0, 3.4 => 0.0, 10.0 => 0.0 },
               ['sensible', 'Cooling'] => { 0.75 => 0.752976, 1.0 => 0.747, 3.4 => 0.6896304, 10.0 => 0.531864 },
               ['latent', 'Cooling'] => { 0.75 => 0.0, 1.0 => 0.0, 3.4 => 0.0, 10.0 => 0.0 } }
  }.freeze

  # wheel power for 1 m3/s of outdoor air: 174.188 Pa on the supply side and 124.42 Pa on 90% of the air flow on the exhaust side,
  # at 55% fan efficiency
  WHEEL_W_PER_M3_PER_S = 316.705455 + 203.596364

  # effectiveness of a wheel at a fraction of its nominal air flow, on the line through the values of its table and held outside
  # the limits of the table, as EnergyPlus does
  def wheel_effectiveness(wheel, type, mode, flow_fraction)
    table = wheel.public_send("#{type}Effectivenessof#{mode}AirFlowCurve").get.to_TableLookup.get
    variable = table.independentVariables.first
    assert_equal([1, 'Linear', 'Linear', [0.75, 1.0]], [table.independentVariables.size, variable.interpolationMethod, variable.extrapolationMethod, variable.values.to_a])
    flow_fraction = flow_fraction.clamp(variable.minimumValue.get, variable.maximumValue.get)
    at_75, at_100 = table.outputValues.map { |value| value / table.normalizationDivisor }
    curve = (at_100 + ((at_75 - at_100) * (1.0 - flow_fraction) / 0.25)).clamp(table.minimumOutput.get, table.maximumOutput.get)
    wheel.public_send("#{type}Effectivenessat100#{mode}AirFlow") * curve
  end

  # heat exchangers in the outdoor air of an air loop, the outermost first
  def wheels_on(air_loop_hvac)
    air_loop_hvac.airLoopHVACOutdoorAirSystem.get.oaComponents.map(&:to_HeatExchangerAirToAirSensibleAndLatent).select(&:is_initialized).map(&:get)
  end

  # check the wheel the measure gave an air loop, its place, its performance and its controls
  # @param type [String] 'ERV' or 'HRV'
  # @param flow_m3_per_s [Double] outdoor air flow the wheel is to be sized for
  # @param tag [String] what the names of the wheel's EMS objects start with
  def check_wheel(air_loop_hvac, type, flow_m3_per_s, tag)
    name = air_loop_hvac.nameString
    model = air_loop_hvac.model
    oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem.get
    wheels = wheels_on(air_loop_hvac)
    assert_equal(["#{name} ERV"], wheels.map(&:nameString))
    wheel = wheels.first
    assert_equal(oa_system.outboardOANode.get.handle, wheel.primaryAirInletModelObject.get.handle, name)
    relief = oa_system.reliefComponents.reject { |component| component.to_Node.is_initialized }
    assert_equal([wheel.handle], relief.map(&:handle), "#{name}: the relief air goes through the wheel")

    # performance
    EFFECTIVENESS[type].each do |(kind, mode), values|
      values.each do |flow_fraction, value|
        assert_in_delta(value, wheel_effectiveness(wheel, kind, mode, flow_fraction), 1e-5, "#{name}: #{type} #{kind} #{mode} at #{flow_fraction} of the nominal air flow")
      end
    end
    assert_in_delta(flow_m3_per_s * WHEEL_W_PER_M3_PER_S, wheel.nominalElectricPower.to_f, 1e-3, name)
    if flow_m3_per_s > 0
      assert_in_delta(flow_m3_per_s, wheel.nominalSupplyAirFlowRate.get, 1e-9, name)
    else
      assert(wheel.isNominalSupplyAirFlowRateAutosized, name)
    end
    assert_equal(['Rotary', true, true, 'MinimumExhaustTemperature'], [wheel.heatExchangerType, wheel.supplyAirOutletTemperatureControl, wheel.economizerLockout, wheel.frostControlType], name)
    assert_in_delta(35.0, OpenStudio.convert(wheel.thresholdTemperature, 'C', 'F').get, 1e-3)

    # the wheel helps to reach the setpoint of the mixed air
    outlet = wheel.primaryAirOutletModelObject.get.to_Node.get
    assert_equal(1, outlet.setpointManagers.size, name)
    manager = outlet.setpointManagers.first.to_SetpointManagerOutdoorAirPretreat.get
    mixed_air = oa_system.mixedAirModelObject.get
    assert_equal([mixed_air, mixed_air, oa_system.outboardOANode.get, oa_system.returnAirModelObject.get].map { |node| node.handle.to_s },
                 [manager.referenceSetpointNode, manager.mixedAirStreamNode, manager.outdoorAirStreamNode, manager.returnAirStreamNode].map { |node| node.get.handle.to_s }, name)
    assert_equal([-99.0, 99.0, 0.00001, 1.0], [manager.minimumSetpointTemperature, manager.maximumSetpointTemperature, manager.minimumSetpointHumidityRatio, manager.maximumSetpointHumidityRatio])
    all_outdoor_air = air_loop_hvac.sizingSystem.allOutdoorAirinCooling && air_loop_hvac.sizingSystem.allOutdoorAirinHeating
    assert_equal(all_outdoor_air ? 'BypassWhenWithinEconomizerLimits' : 'BypassWhenOAFlowGreaterThanMinimum', oa_system.getControllerOutdoorAir.getHeatRecoveryBypassControlType.get, name)

    # EMS makes the wheel available when it helps
    schedule = wheel.availabilitySchedule.to_ScheduleConstant.get
    assert_equal("#{name} ERV Bypass Control", schedule.nameString)
    { 'toa' => ['System Node Temperature', oa_system.outboardOANode.get], 'tra' => ['System Node Temperature', oa_system.returnAirModelObject.get],
      'tsp' => ['System Node Setpoint Temperature', outlet] }.each do |variable, (output, node)|
      sensor = model.getEnergyManagementSystemSensorByName("#{tag}_#{variable}").get
      assert_equal([output, node.nameString], [sensor.outputVariableOrMeterName, sensor.keyName], "#{name}: #{variable}")
    end
    actuator = model.getEnergyManagementSystemActuatorByName("#{tag}_avail").get
    assert_equal([schedule.handle.to_s, 'Schedule:Constant', 'Schedule Value'], [actuator.actuatedComponent.get.handle.to_s, actuator.actuatedComponentType, actuator.actuatedComponentControlType])
    program = model.getEnergyManagementSystemProgramByName("#{tag}_program").get
    { [0, 20, 10] => 1, [0, 20, -5] => 0, [0, 0.4, 10] => 0, [0, 20, 0.4] => 0, [0, 0.6, 0.6] => 1, [30, 22, 15] => 1, [30, 22, 35] => 0,
      [30, 29.6, 15] => 0, [30, 22, 29.6] => 0, [30, 29.4, 29.4] => 1, [15, 20, 10] => 0 }.each do |(outdoor, return_air, setpoint), available|
      assert_equal(available, availability_from(program, tag, 'toa' => outdoor, 'tra' => return_air, 'tsp' => setpoint),
                   "outdoor air #{outdoor}, return air #{return_air}, setpoint #{setpoint}")
    end
    managers = model.getEnergyManagementSystemProgramCallingManagers.select { |m| m.programs.any? { |p| p.handle == program.handle } }
    assert_equal([['ERV Bypass Control', 'AfterPredictorAfterHVACManagers']], managers.map { |m| [m.nameString, m.callingPoint] })
  end

  # run an EMS program of the measure, which is made of IF, ELSEIF, ELSE and SET lines
  def availability_from(program, tag, values)
    ruby = program.lines.map(&:strip).reject(&:empty?).map do |line|
      line = line.sub(/\AELSEIF/, 'elsif').sub(/\AIF/, 'if').sub(/\AELSE\z/, 'else').sub(/\AENDIF/, 'end').sub(/\ASET /, '')
      line.sub(/\A(els)?if (.*)\z/, '\1if (\2)').sub("#{tag}_avail", 'available').gsub(/#{tag}_(toa|tra|tsp)/) { values.fetch(Regexp.last_match(1)).to_f.to_s }
    end
    eval("available = nil\n#{ruby.join("\n")}\navailable") # rubocop:disable Security/Eval
  end

  # give every space of a zone an outdoor air flow rate and nothing else
  def set_outdoor_air(zone, flow_m3_per_s)
    zone.spaces.each do |space|
      outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(space.model)
      assert(outdoor_air.setOutdoorAirFlowRate(flow_m3_per_s))
      assert(space.setDesignSpecificationOutdoorAir(outdoor_air))
    end
  end

  # give an air loop a heat exchanger
  def add_heat_exchanger(air_loop_hvac, name)
    heat_exchanger = OpenStudio::Model::HeatExchangerAirToAirSensibleAndLatent.new(air_loop_hvac.model)
    heat_exchanger.setName(name)
    assert(heat_exchanger.addToNode(air_loop_hvac.airLoopHVACOutdoorAirSystem.get.outboardOANode.get))
    heat_exchanger
  end

  # Energy recovery is added when asked for, replaces what an air loop has, and leaves dining rooms alone
  def test_energy_recovery
    puts "\n######\nTEST:test_energy_recovery\n######\n"
    [false, true].each do |hr|
      # climate zone 7A, a humid one
      model = load_model(model_input_path('380_small_office_psz_gas_coil_7A.osm'))
      air_loops = sorted_air_loops(model)
      with_erv, dining, all_outdoor_air, no_outdoor_air = air_loops
      flows = air_loops.each_with_index.to_h { |air_loop_hvac, i| [air_loop_hvac, 0.05 + (0.01 * i)] }
      flows[no_outdoor_air] = 0.0
      flows.each { |air_loop_hvac, flow| set_outdoor_air(air_loop_hvac.thermalZones.first, flow) }
      add_heat_exchanger(with_erv, 'Old ERV')
      add_heat_exchanger(dining, 'Dining ERV')
      set_space_type(dining.thermalZones.first, 'FullServiceRestaurant', 'Dining')
      all_outdoor_air.sizingSystem.setAllOutdoorAirinCooling(true)
      all_outdoor_air.sizingSystem.setAllOutdoorAirinHeating(true)
      # an EMS program the model has before counts in the names of the new ones
      OpenStudio::Model::EnergyManagementSystemProgram.new(model).setName('Other_Program')

      result, returned = run_measure(model, { 'hr' => hr })
      assert_success(result, returned)
      assert_equal(air_loops.size, adv_rtus(model).size)
      assert_equal(['Dining ERV'], wheels_on(dining).map(&:nameString))
      if hr
        assert_equal(["The user selected to add energy recovery to the HP-RTUs, but thermal zone #{dining.thermalZones.first.name} is a non-applicable space type for energy recovery. Any existing energy recovery will remain for consistancy, but no new energy recovery will be added."],
                     texts(result.warnings))
        recovery = air_loops - [dining]
        recovery.each_with_index { |air_loop_hvac, i| check_wheel(air_loop_hvac, 'ERV', flows[air_loop_hvac], "erv_bypass_#{i + 2}") }
        assert_equal([recovery.size + 1, recovery.size + 1, recovery.size], [model.getHeatExchangerAirToAirSensibleAndLatents.size, model.getEnergyManagementSystemPrograms.size, model.getSetpointManagerOutdoorAirPretreats.size])
      else
        assert_empty(texts(result.warnings))
        assert_equal(['Dining ERV', 'Old ERV'], model.getHeatExchangerAirToAirSensibleAndLatents.map(&:nameString).sort)
        assert_equal([1, 0], [model.getEnergyManagementSystemPrograms.size, model.getSetpointManagerOutdoorAirPretreats.size])
      end
    end
  end

  # Heat recovery without moisture in a dry climate, and what happens to a heat exchanger with another name
  def test_heat_recovery_in_a_dry_climate
    puts "\n######\nTEST:test_heat_recovery_in_a_dry_climate\n######\n"
    # climate zone 6B
    model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
    air_loops = sorted_air_loops(model)
    air_loops.each_with_index { |air_loop_hvac, i| set_outdoor_air(air_loop_hvac.thermalZones.first, 0.1 + (0.1 * i)) }
    result, returned = run_measure(model, { 'hr' => true, 'dcv' => true })
    assert_success(result, returned)
    # with demand control ventilation the wheel still has the size of the design outdoor air
    air_loops.each_with_index { |air_loop_hvac, i| check_wheel(air_loop_hvac, 'HRV', 0.1 + (0.1 * i), "erv_bypass_#{i + 1}") }
    assert_equal([true], air_loops.map { |air_loop_hvac| outdoor_air_controller(air_loop_hvac).controllerMechanicalVentilation.demandControlledVentilation }.uniq)
  end

  # Restaurants get no energy recovery, and keep what they have
  def test_no_energy_recovery_in_restaurants
    puts "\n######\nTEST:test_no_energy_recovery_in_restaurants\n######\n"
    ['RFF', 'RSD', 'QuickServiceRestaurant', 'FullServiceRestaurant'].each do |building_type|
      model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
      assert(model.getBuilding.setStandardsBuildingType(building_type))
      add_heat_exchanger(sorted_air_loops(model).first, 'Old ERV')
      result, returned = run_measure(model, { 'hr' => true })
      assert_success(result, returned)
      assert_equal(2, adv_rtus(model).size)
      assert_equal(['Old ERV'], model.getHeatExchangerAirToAirSensibleAndLatents.map(&:nameString))
      assert_equal(["The user chose to include energy recovery in the high-efficiency RTUs, but the building type -#{building_type}- is not applicable for energy recovery. Energy recovery will not be added."],
                   texts(result.warnings))
    end
  end

  # change the last air loop of a model so that the measure cannot replace its unit
  UNSUPPORTED = {
    'fan' => [->(air_loop, unit) { unit.setSupplyFan(OpenStudio::Model::FanSystemModel.new(air_loop.model)) }, 'Supply fan type for %s not supported.'],
    'fan schedule' => [->(air_loop, unit) { unit.supplyFan.get.to_FanOnOff.get.setAvailabilitySchedule(OpenStudio::Model::ScheduleCompact.new(air_loop.model)) }, 'Supply fan availability schedule type for'],
    'terminal' => [lambda do |air_loop, _unit|
      zone = air_loop.thermalZones.first
      schedule = air_loop.model.alwaysOnDiscreteSchedule
      terminal = OpenStudio::Model::AirTerminalSingleDuctParallelPIUReheat.new(air_loop.model, schedule, OpenStudio::Model::FanConstantVolume.new(air_loop.model, schedule),
                                                                                OpenStudio::Model::CoilHeatingElectric.new(air_loop.model, schedule))
      air_loop.removeBranchForZone(zone)
      air_loop.addBranchForZone(zone, terminal)
    end, 'Terminal box type for air loop %s not supported.'],
    'outdoor air flow' => [->(air_loop, _unit) { air_loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.autosizeMinimumOutdoorAirFlowRate || true }, 'No outdoor air sizing information was found for']
  }.freeze

  # A unit the measure cannot replace is an error that says why
  def test_unsupported_units_are_errors
    puts "\n######\nTEST:test_unsupported_units_are_errors\n######\n"
    UNSUPPORTED.each do |what, (change, message)|
      model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
      air_loop_hvac = sorted_air_loops(model).last
      assert(change.call(air_loop_hvac, unit_on(air_loop_hvac)), what)
      result, returned = run_measure(model)
      refute(returned, what)
      assert_equal('Fail', result.value.valueName, what)
      assert_equal(1, texts(result.errors).count { |text| text.include?(format(message, air_loop_hvac.name)) }, "#{what}: #{texts(result.errors)}")
    end
  end

  # The debugging messages say what is done to each unit, in the order of the air loops
  def test_debugging_outputs
    puts "\n######\nTEST:test_debugging_outputs\n######\n"
    { '380_Small_Office_psz_gas_1zone_6b.osm' => [], '310_PSZ-AC with gas boiler.osm' => ['--- adding existing main water heating coil back to the hot water loop'] }.each do |osm_name, for_water|
      model = load_model(model_input_path(osm_name))
      set_space_type(sorted_air_loops(model).last.thermalZones.first, 'SmallOffice', 'WholeBuilding - Sm Office')
      result, returned = run_measure(model, { 'debug_verbose' => true, 'hr' => true, 'dcv' => true })
      assert_success(result, returned)
      infos = texts(result.info)
      sorted_air_loops(model).each do |air_loop_hvac|
        from = infos.index("### processing air loop: #{air_loop_hvac.name} ")
        refute_nil(from)
        of_loop = infos[(from + 1)..].take_while { |text| !text.start_with?('### processing') }
        expected = ["--- found unitary system object: #{air_loop_hvac.name}", '--- deleting applicable equipment from the air loop', '--- adding new cooling coil',
                    '--- adding new backup heating coil', *for_water, '--- adding new unitary system', '--- adding DCV', '--- adding H/ERV']
        assert_equal(expected, of_loop & expected, air_loop_hvac.nameString)
        # the capacity and airflow of the high stage are those of the coil it replaces, and the fan has a line of its own
        stage = unit_on(air_loop_hvac).coolingCoil.get.to_CoilCoolingDXMultiSpeed.get.stages.last
        { 'capacity_w' => stage.grossRatedTotalCoolingCapacity.get, 'airflow_m_3_per_s' => stage.ratedAirFlowRate.get }.each do |quantity, value|
          reported = of_loop.filter_map { |text| text[/\A--- stage 3 \| reference_#{quantity} = (.+)/, 1] }
          assert_equal(1, reported.size)
          assert_in_delta(value, reported.first.to_f, 1e-6, quantity)
        end
        assert_equal(1, of_loop.count { |text| text.start_with?("fan summary: #{air_loop_hvac.name} | impeller=") })
      end
      quiet = run_measure(load_model(model_input_path(osm_name))).first
      assert_empty(texts(quiet.info).grep(/\A(###|---|fan summary)/))
    end
  end

  # TODO: a model without a building type gives an error, which stops the workflow, but the measure returns true
  def test_building_without_a_type_is_an_error
    puts "\n######\nTEST:test_building_without_a_type_is_an_error\n######\n"
    model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
    model.getBuilding.resetStandardsBuildingType
    before = model.to_s
    result, returned = run_measure(model)
    assert_equal('Fail', result.value.valueName)
    assert_equal(['Building type not found.'], texts(result.errors))
    assert(returned)
    assert_equal(before, model.to_s)
  end

  # Run the measure and collect the HVAC creator specs it applies to the model
  # @return [Array] the specs, in the order they are applied, the result and what run returned
  def run_and_collect_specs(model, arguments)
    specs = []
    test = self
    measure = UpgradeHvacRtuAdv.new
    measure.define_singleton_method(:apply_spec) do |target, runner, spec|
      if target.equal?(model)
        specs << spec
        checked = OpenstudioStandards::HVAC.check_hvac_spec(target, spec)
        test.assert(checked[:valid], checked[:errors].join("\n"))
        test.assert_empty(checked[:warnings])
      end
      super(target, runner, spec)
    end
    [specs, *run_measure(model, arguments, measure: measure)]
  end

  # The specs the measure applies are valid, and only as many as it needs
  def test_specs_are_valid
    puts "\n######\nTEST:test_specs_are_valid\n######\n"
    ['310_PSZ-AC with gas boiler.osm', '310_PSZ-AC with electric coil.osm', '380_Small_Office_psz_gas_1zone_6b.osm'].each do |osm_name|
      model = load_model(model_input_path(osm_name))
      num_air_loops = model.getAirLoopHVACs.size
      specs, result, returned = run_and_collect_specs(model, { 'hr' => true, 'dcv' => true })
      assert_success(result, returned)
      assert_equal(2, specs.size, 'one spec for the units and one for energy recovery')
      assert_equal(2 * num_air_loops, specs.first[:retrofit_info].count { |entry| entry[:operation] == 'replace' }, 'a unit and a terminal for each air loop')
      in_model = model.getCurves.map(&:nameString)
      assert_equal(33, specs.first[:curves].size)
      specs.first[:curves].each { |curve| assert_equal(1, in_model.count(curve[:name]), curve[:name]) }
    end
  end

  # A spec that cannot be built fails the measure
  def test_a_wrong_spec_fails_the_measure
    puts "\n######\nTEST:test_a_wrong_spec_fails_the_measure\n######\n"
    { 'value OpenStudio refuses' => { vav: { min_flow_frac: -1.0 } }, 'key that nothing reads' => { min_flow_frac: 0.5 } }.each do |what, change|
      measure = UpgradeHvacRtuAdv.new
      measure.define_singleton_method(:high_efficiency_rtu_spec) do |*arguments|
        spec = super(*arguments)
        spec[:retrofit_info].last[:with].merge!(change)
        spec
      end
      result, returned = run_measure(load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm')), measure: measure)
      refute(returned, what)
      assert_equal('Fail', result.value.valueName, what)
      assert_equal(1, texts(result.errors).count { |text| text.start_with?('Could not make the HVAC changes: ') }, what)
    end
  end

  # units that stopped the measure with an exception before
  UNSUPPORTED_PARTS = {
    'cooling coil' => [->(air_loop, unit) { unit.setCoolingCoil(OpenStudio::Model::CoilCoolingDXVariableSpeed.new(air_loop.model)) }, 'Original cooling coil of %s is of type OS:Coil:Cooling:DX:VariableSpeed'],
    'heating coil' => [->(air_loop, unit) { unit.setHeatingCoil(OpenStudio::Model::CoilHeatingGasMultiStage.new(air_loop.model)) }, 'Heating coil for %s is of an unsupported type.'],
    'cooling coil airflow' => [->(_air_loop, unit) { unit.coolingCoil.get.to_CoilCoolingDXSingleSpeed.get.autosizeRatedAirFlowRate || true }, 'Original cooling coil airflow for %s not found.'],
    'cooling coil capacity' => [->(_air_loop, unit) { unit.coolingCoil.get.to_CoilCoolingDXSingleSpeed.get.autosizeRatedTotalCoolingCapacity || true }, 'Original cooling coil capacity for %s not found.'],
    'heating coil capacity' => [->(_air_loop, unit) { unit.heatingCoil.get.to_CoilHeatingGas.get.autosizeNominalCapacity || true }, 'Original heating coil capacity for %s not found.'],
    'design airflow' => [->(air_loop, _unit) { air_loop.autosizeDesignSupplyAirFlowRate || true }, 'No sizing data available for air loop %s zone terminal box.'],
    'control zone and fan schedule' => [lambda do |_air_loop, unit|
      unit.resetControllingZoneorThermostatLocation
      unit.resetSupplyAirFanOperatingModeSchedule
      true
    end, 'The unitary system of %s has no control zone, no supply fan operating mode schedule, which this measure needs.'],
    'parts without a unit' => [lambda do |air_loop, unit|
      coils = [unit.coolingCoil.get.clone(air_loop.model), unit.heatingCoil.get.clone(air_loop.model)]
      unit.remove
      coils.all? { |coil| coil.to_StraightComponent.get.addToNode(air_loop.supplyOutletNode) }
    end, '%s has no unitary system with a cooling coil.']
  }.freeze

  # They are errors that say why, and the model is left as it was, although the unit is the last of two
  def test_an_error_changes_nothing
    puts "\n######\nTEST:test_an_error_changes_nothing\n######\n"
    UNSUPPORTED.merge(UNSUPPORTED_PARTS).each do |what, (change, message)|
      model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
      air_loop_hvac = sorted_air_loops(model).last
      assert(change.call(air_loop_hvac, unit_on(air_loop_hvac)), what)
      before = model.to_s
      result, returned = run_measure(model, { 'hr' => true, 'dcv' => true })
      refute(returned, what)
      assert_equal('Fail', result.value.valueName, what)
      assert_equal(1, texts(result.errors).size, "#{what}: #{texts(result.errors)}")
      assert_includes(texts(result.errors).first, format(message, air_loop_hvac.name), what)
      assert_equal(before, model.to_s, what)
    end
  end

  # A supply fan with an availability schedule that varies keeps it, a unit with a two speed coil has the capacity of its high speed,
  # and coils and fans beside the unit are gone
  def test_units_with_other_parts
    puts "\n######\nTEST:test_units_with_other_parts\n######\n"
    model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
    first, last = sorted_air_loops(model)
    schedule = OpenStudio::Model::ScheduleRuleset.new(model, 1.0)
    schedule.setName('Varying Fan Schedule')
    assert(unit_on(first).supplyFan.get.to_FanOnOff.get.setAvailabilitySchedule(schedule))
    two_speed = OpenStudio::Model::CoilCoolingDXTwoSpeed.new(model)
    two_speed.setRatedHighSpeedTotalCoolingCapacity(30_000.0)
    two_speed.setRatedHighSpeedAirFlowRate(1.6)
    assert(unit_on(last).setCoolingCoil(two_speed))
    booster = OpenStudio::Model::FanConstantVolume.new(model)
    booster.setName('Booster')
    assert(booster.addToNode(last.supplyInletNode))
    result, returned = run_measure(model)
    assert_success(result, returned)

    assert_equal('Varying Fan Schedule', unit_on(first).supplyFan.get.to_FanVariableVolume.get.availabilitySchedule.nameString)
    stage = unit_on(last).coolingCoil.get.to_CoilCoolingDXMultiSpeed.get.stages.last
    assert_in_delta(30_000.0, stage.grossRatedTotalCoolingCapacity.get, 1e-6)
    assert_in_delta(1.6, stage.ratedAirFlowRate.get, 1e-9)
    assert(model.getFanConstantVolumeByName('Booster').empty?)
    [first, last].each { |air_loop_hvac| assert_equal(1, air_loop_hvac.supplyComponents.count { |component| component.iddObjectType.valueName.to_s.match?(/Fan|Unitary|Coil/) }) }
  end

  # A wheel is replaced whatever its name is
  def test_wheel_with_another_name_is_replaced
    puts "\n######\nTEST:test_wheel_with_another_name_is_replaced\n######\n"
    model = load_model(model_input_path('380_Small_Office_psz_gas_1zone_6b.osm'))
    air_loops = sorted_air_loops(model)
    air_loops.each { |air_loop_hvac| set_outdoor_air(air_loop_hvac.thermalZones.first, 0.1) }
    add_heat_exchanger(air_loops.first, 'Heat Wheel')
    result, returned = run_measure(model, { 'hr' => true })
    assert_success(result, returned)
    air_loops.each_with_index { |air_loop_hvac, i| check_wheel(air_loop_hvac, 'HRV', 0.1, "erv_bypass_#{i + 1}") }
    assert_equal(2, model.getHeatExchangerAirToAirSensibleAndLatents.size)
  end
end
