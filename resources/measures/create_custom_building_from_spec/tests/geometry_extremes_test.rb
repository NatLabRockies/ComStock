# ComStock™, Copyright (c) 2026 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# Geometry stage tests at the edges of what the ComStock sampling distributions produce: for
# each building type and subtype, the smallest and largest floor plates, the most stories,
# the largest floor area, and the squarest and most elongated aspect ratios, with the
# options_lookup.tsv arguments a datapoint gets. Each runs create_custom_building_from_spec
# up to its bar geometry, about a second apiece. The forms known to fail are built too. The
# forms come from geometry_cases.json; geometry_sweep.rb runs every form, and
# generate_geometry_cases.rb rebuilds the file.

require_relative '../../../../test/helpers/minitest_helper'
require_relative 'spec_measure_runner'
require_relative 'geometry_cases'

class CreateCustomBuildingFromSpecGeometryExtremesTest < Minitest::Test
  include SpecMeasureRunner

  def build_and_check(geometry_case)
    known = GeometryCases::KNOWN_FAILURES[geometry_case.key]
    begin
      model, result, = run_spec_measure("geometry_#{geometry_case.slug}", form_datapoint_args(geometry_case.arguments), geometry_only: true, save: false)
    rescue StandardError
      raise unless known

      skip("Known geometry failure: #{known}")
    end
    errors = result.errors.map(&:logMessage)
    if known
      skip("Known geometry failure: #{known}") unless result.value.valueName == 'Success'
      flunk("#{geometry_case.name} now builds; take it out of GeometryCases::KNOWN_FAILURES (#{known})")
    end

    assert_equal('Success', result.value.valueName, "#{geometry_case.name}:\n#{errors.join("\n")}")
    assert_empty(errors)
    refute_empty(model.getSpaces, 'no spaces were built')
    built_ft2 = OpenStudio.convert(model.getBuilding.floorArea, 'm^2', 'ft^2').get
    assert_in_delta(geometry_case.floor_area_ft2, built_ft2, geometry_case.floor_area_ft2 * 0.01, 'floor area within 1% of the sampled area')
  end

  # the extremes, then the forms known to fail that are not among them
  extremes = GeometryCases.extremes
  (extremes + GeometryCases.known_failures.reject { |c| extremes.any? { |e| e.key == c.key } }).each do |geometry_case|
    define_method("test_#{geometry_case.kind.tr(' ', '_')}_#{geometry_case.slug}") do
      build_and_check(geometry_case)
    end
  end

  # A story count or floor area the distributions can sample but options_lookup.tsv has no row
  # for fails the datapoint before it starts. The estimation outputs own the fix, so this
  # reports them rather than failing.
  def test_every_sampled_form_option_has_a_lookup_row
    unmapped = GeometryCases.data.fetch('unmapped_options')
    skip("Sampled options without an options_lookup.tsv row: #{unmapped.map { |u| "#{u['parameter']}=#{u['option']} (#{u['where']})" }.join('; ')}") unless unmapped.empty?
  end
end
