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
  # Stops create_custom_building_from_spec once its bar geometry is built, for tests of the
  # geometry stage alone. The measure and the gem run unchanged up to that point; weather,
  # constructions, loads, HVAC and the sizing runs after it are skipped, which takes a
  # building from 20 s or more to about 1 s. The measure has no argument for this, so the
  # gem call is wrapped and handed comstock-typical's geometry_only keyword.
  module StopAfterGeometry
    # whether the installed comstock-typical has the geometry_only keyword
    GEM_GEOMETRY_ONLY = OpenstudioStandards::CreateTypical.method(:create_custom_building_from_spec).parameters.include?([:key, :geometry_only])

    # comstock-typical's custom building entry point
    module CreateTypical
      # Passes geometry_only when the runner asks to stop after geometry.
      def create_custom_building_from_spec(model, spec, **options)
        return super unless Thread.current[:spec_geometry_only]
        return super(model, spec, **options, geometry_only: true) if GEM_GEOMETRY_ONLY

        catch(:spec_geometry_built) { super }
      end
    end

    # For a comstock-typical older than the geometry_only keyword: leaves
    # create_custom_building_from_spec as soon as the bar is built. Remove with GEM_GEOMETRY_ONLY
    # once the Gemfile ref includes the keyword.
    module Geometry
      # Builds the bar, then leaves create_custom_building_from_spec when stopping after geometry.
      def create_bar_from_space_type_ratios(model, args)
        built = super
        throw(:spec_geometry_built, built) if Thread.current[:spec_geometry_only]
        built
      end
    end
  end
  OpenstudioStandards::CreateTypical.singleton_class.prepend(StopAfterGeometry::CreateTypical)
  OpenstudioStandards::Geometry.singleton_class.prepend(StopAfterGeometry::Geometry) unless StopAfterGeometry::GEM_GEOMETRY_ONLY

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

  # The shared arguments, then a building form's options_lookup.tsv arguments over them.
  #
  # @param form [Hash{String => String}] the form's arguments, as GeometryCases::Case#arguments
  def form_datapoint_args(form)
    base_datapoint_args(form.fetch('bldg_type_a'), form.fetch('total_bldg_floor_area'), form.fetch('num_stories_above_grade')).merge(form)
  end

  # The test weather file whose .ddy carries every design day in the measure's DDY_LIST,
  # including the monthly cooling days; without them the sizing run has no design days.
  LOCATIONS = {
    los_angeles: { climate_zone: 'ASHRAE 169-2013-3B', epw: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw' }
  }.freeze

  # Run the measure on an empty model in its own run directory, where the sizing runs land.
  # Argument values may be given as strings, the way options_lookup.tsv gives them.
  #
  # @param geometry_only [Boolean] stop once the bar geometry is built
  # @param save [Boolean] write the model to out.osm in the run directory
  # @return [Array(OpenStudio::Model::Model, OpenStudio::Measure::OSResult, String)] the
  #   model, the measure result, and the run directory
  def run_spec_measure(test_name, args, geometry_only: false, save: true)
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
      Thread.current[:spec_geometry_only] = geometry_only
      measure.run(model, runner, argument_map)
    ensure
      Thread.current[:spec_geometry_only] = nil
    end
    result = runner.result

    puts "measure results for #{test_name}"
    show_output(result)
    model.save(OpenStudio::Path.new(File.join(run_dir, 'out.osm')), true) if save

    [model, result, run_dir]
  end
end
