# ComStock™, Copyright (c) 2026 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# Runs create_custom_building_from_spec the way a ComStock datapoint does: an empty model, the
# buildstock arguments, and a weather file found through the workflow's file paths. Shared by
# the end-to-end tests, which cover what the retired create_bar_from_building_type_ratios and
# create_typical_building_from_model tests used to, but on the path production takes.

require 'fileutils'
require 'openstudio'
require 'openstudio/measure/ShowRunnerOutput'
require_relative '../measure'

module SpecMeasureRunner
  WEATHER_DIR = File.expand_path('../../../tests/weather', __dir__)
  OUTPUT_DIR = File.expand_path('output', __dir__)

  # Arguments every test datapoint shares. Values not given here take the measure defaults.
  def base_datapoint_args(building_type, total_area_ft2, stories_above_grade, weather: :los_angeles)
    location = LOCATIONS.fetch(weather)
    {
      'bldg_type_a' => building_type,
      'bldg_subtype_a' => 'NA',
      'total_bldg_floor_area' => total_area_ft2.to_f,
      'num_stories_above_grade' => stories_above_grade.to_f,
      'num_stories_below_grade' => 0,
      'template' => 'ComStock 90.1-2013',
      'climate_zone' => location[:climate_zone],
      'weather_file_name' => location[:epw],
      # a string argument; substituted for YEAR in AMY weather file names, unused for TMY3
      'year' => '2018',
      # production always samples one; without it the typical lighting path has no technology
      'lighting_generation' => 'gen4_led',
      # every building_type row of options_lookup.tsv sets this; the measure's default (false)
      # intersects the stories with each other, a path production never takes
      'make_mid_story_surfaces_adiabatic' => true
    }
  end

  # The test weather file whose .ddy carries every design day in the measure's DDY_LIST,
  # including the monthly cooling days; without them the sizing run has no design days.
  LOCATIONS = {
    los_angeles: { climate_zone: 'ASHRAE 169-2013-3B', epw: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw' }
  }.freeze

  # Run the measure on an empty model in its own run directory, where the sizing runs land.
  #
  # @return [Array(OpenStudio::Model::Model, OpenStudio::Measure::OSResult, String)] the
  #   model, the measure result, and the run directory
  def run_spec_measure(test_name, args)
    run_dir = File.join(OUTPUT_DIR, test_name.to_s)
    FileUtils.rm_rf(run_dir)
    FileUtils.mkdir_p(run_dir)

    model = OpenStudio::Model::Model.new
    workflow = OpenStudio::WorkflowJSON.new
    workflow.addFilePath(WEATHER_DIR)
    runner = OpenStudio::Measure::OSRunner.new(workflow)

    measure = CreateCustomBuildingFromSpec.new
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    arguments.each do |arg|
      temp_arg_var = arg.clone
      assert(temp_arg_var.setValue(args[arg.name]), "could not set #{arg.name} to #{args[arg.name]}") if args.key?(arg.name)
      argument_map[arg.name] = temp_arg_var
    end

    Dir.chdir(run_dir) do
      reset_log
      measure.run(model, runner, argument_map)
    end
    result = runner.result

    puts "measure results for #{test_name}"
    show_output(result)
    model.save(OpenStudio::Path.new(File.join(run_dir, 'out.osm')), true)

    [model, result, run_dir]
  end
end
